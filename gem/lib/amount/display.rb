# frozen_string_literal: true

require "bigdecimal"

class Amount
  # Formats amounts for UI output without changing their type.
  class Display
    # Rounds to `decimals` places (negative rounds to tens, hundreds, ...),
    # like `ui`'s `direction:`. The direction is by magnitude: `:floor` rounds
    # toward zero and `:ceil` away from it, so a negative amount rounds like
    # its positive and never displays more than it is. The rounded value is
    # never negative zero.
    # @param value [BigDecimal]
    # @param decimals [Integer]
    # @param direction [Symbol]
    # @return [BigDecimal]
    def self.round(value, decimals, direction)
      factor = BigDecimal(10)**decimals
      scaled = value.abs * factor
      magnitude = direction == :ceil ? scaled.ceil : scaled.floor
      (value.negative? ? -magnitude : magnitude) / factor
    end

    # Writes `value` with exactly `decimals` places, as `format("%.Nf")`
    # would, but from the exact digits: `format` converts to a Float, which
    # shows noise past ~16 significant digits (18-decimal 34.99 printed as
    # "34.990000000000001990"). Digits past `decimals` are cut, so round
    # first. Never writes a negative zero.
    # @param value [BigDecimal]
    # @param decimals [Integer]
    # @return [String]
    def self.fixed(value, decimals)
      whole, fraction = value.abs.to_s("F").split(".")
      digits = decimals.positive? ? "#{whole}.#{fraction.ljust(decimals, "0")[0, decimals]}" : whole
      value.negative? && digits.match?(/[1-9]/) ? "-#{digits}" : digits
    end

    # @param amount [Amount]
    def initialize(amount)
      @amount = amount
      @entry = amount.registry_entry
    end

    # @return [String]
    def formatted
      self.class.fixed(@amount.decimal, @entry.decimals)
    end

    # @param unit [Symbol, nil]
    # @param direction [Symbol]
    # @param decorated [Boolean] when `false`, omit the display symbol and
    #   return just the rounded number. Useful when the caller renders the
    #   currency label separately (e.g. in a column header or a chip).
    # @param trim_zeros [Boolean, nil] strip trailing zeros from the formatted
    #   number. When `nil` (the default), falls back to the display unit's
    #   setting, then the registry entry's setting. An explicit `true` or
    #   `false` overrides both.
    # @param locale [Symbol, String, nil] format the number with this locale's
    #   `number.format` delimiter and separator (requires I18n). When `nil`,
    #   uses `I18n.locale` if `Amount.localize` is true, else plain output.
    # @param compact [Boolean, Hash] show numbers of one thousand or more in
    #   compact notation (`1.5M`, or `1,5 Mio.` with a locale's
    #   `number.human.decimal_units` keys). `true` keeps 3 significant digits;
    #   `{ precision: 2 }` changes that. Rounds in `direction` and trims
    #   trailing zeros. The label and template wrap the compacted number; plural
    #   labels agree with the full value. See {Compact}.
    # @return [String]
    # @example
    #   Amount.of_usdc("1.50").ui                       # => "$1.50"
    #   Amount.of_usdc("1.50").ui(decorated: false)     # => "1.50"
    #   Amount.of_gold("1").ui(unit: :gram)             # => "31.10 g"
    #   Amount.of_gold("1").ui(unit: :gram, decorated: false)  # => "31.10"
    #   Amount.of_sol("2.5").ui(trim_zeros: true)       # => "2.5 SOL"
    #   # EUR registered with display_format: "%u%n"; de.yml has
    #   # amounts.formats.eur: "%n\u00A0%u"
    #   Amount.of_eur("12.5").ui(locale: :en)           # => "€12.50"
    #   Amount.of_eur("12.5").ui(locale: :de)           # => "12,50\u00A0€"
    #   Amount.of_usd("1500000").ui(compact: true)      # => "$1.5M"
    #   Amount.of_tokens(50_000_000).ui(compact: true, decorated: false)  # => "50M"
    def ui(unit: nil, direction: :floor, decorated: true, trim_zeros: nil, locale: nil, compact: false)
      locale = Locale.effective(locale)
      precision = Compact.precision(compact)
      spec = @entry.display_unit(unit) if unit
      value = spec ? @amount.decimal * Amount.coerce_decimal(spec[:scale]) : @amount.decimal
      decimals = spec&.dig(:ui_decimals) || @entry.ui_decimals
      rounded = round(value, decimals, direction)
      formatted =
        if precision && Compact.applies?(value)
          Compact.format(value, precision:, direction:, locale:)
        else
          format_number(rounded, decimals, resolve_trim(trim_zeros, spec), locale)
        end
      return formatted unless decorated

      decorate(formatted, rounded, unit, spec, locale)
    end

    # The unit label alone, for column headers and chips that render it
    # separately. Follows the same rules as `ui`: translated through I18n only
    # when a locale is given or `Amount.localize` is true, else `display_symbol`
    # (or the display unit's `:symbol`).
    # @param unit [Symbol, nil] display unit
    # @param locale [Symbol, String, nil]
    # @param count [Numeric, String, nil] the number the label agrees with, for
    #   plural labels. Without it the `:other` form is used.
    # @return [String]
    # @example
    #   Amount.of_searches(3).unit_label(locale: :de)  # => "Suchen"
    #   Amount.of_searches(1).unit_label(count: 1)     # => "search" (hash display_symbol)
    def unit_label(unit: nil, locale: nil, count: nil)
      count = Amount.coerce_decimal(count) unless count.nil?
      label(unit, Locale.effective(locale), nil, count)
    end

    # @return [String]
    def to_s
      rounded = round(@amount.decimal, @entry.ui_decimals, :floor)
      "#{@entry.symbol}|#{format_number(rounded, @entry.ui_decimals, false)}"
    end

    # @param unit [Symbol]
    # @return [BigDecimal]
    def in_unit(unit)
      unit_spec = @entry.display_unit(unit)
      @amount.decimal * Amount.coerce_decimal(unit_spec[:scale])
    end

    private

    # Places the number and its label with the template from
    # {Formattable#display_format}. The label agrees with `count`, the number
    # as displayed. Without a label there is nothing to place, so the number is
    # returned alone.
    def decorate(number, count, unit, spec, locale)
      label = label(unit, locale, spec, count)
      return number if label.nil? || label.empty?

      Formattable.fill(@amount.display_format(unit:, locale:), number:, label:)
    end

    def label(unit, locale, spec = nil, count = nil)
      spec ||= @entry.display_unit(unit) if unit
      if spec
        return Locale.plain(spec[:symbol] || @entry.display_symbol, count) unless locale

        Locale.unit_label(@entry, unit.to_sym, spec, locale, count)
      else
        locale ? Locale.type_label(@entry, locale, count) : Locale.plain(@entry.display_symbol, count)
      end
    end

    def round(value, decimals, direction)
      self.class.round(value, decimals, direction)
    end

    def format_number(value, decimals, trim, locale = nil)
      str = self.class.fixed(value, decimals)
      str = str.sub(/(\.\d*?)0+\z/, '\1').chomp('.') if trim
      locale ? Locale.apply(str, locale) : str
    end

    def resolve_trim(call_site, spec = nil)
      return call_site unless call_site.nil?
      return spec[:trim_zeros] if spec&.key?(:trim_zeros)

      @entry.trim_zeros
    end
  end
end
