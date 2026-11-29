require "did_you_mean"

module ResoCli
  # A standing filter that can't be used (bad field or value, rejected by the MLS, matches nothing)
  FilterError = Class.new(StandardError)

  # Standing filters saved with an MLS connection (its "filters" list), e.g.
  # "OriginatingSystemName eq 'CRMLS'" to narrow a nationwide feed to one MLS.
  # They're ANDed into the $filter of every query sent to that MLS, for each resource
  # that has all the fields the filter names (so a Property filter isn't sent to a
  # resource where it would fail).
  module MlsFilters
    # A quoted OData literal, optionally typed: 'Active', PropertyEnums.StandardStatus'Active', duration'P1D'
    STRING_LITERAL = /(?:[A-Za-z_][\w.]*)?'(?:[^']|'')*'/
    # OData operators, functions and literals that look like names but aren't fields
    KEYWORDS = %w[
      and or not eq ne gt ge lt le has in add sub mul div divby mod true false null
      contains startswith endswith length indexof substring tolower toupper trim concat matchespattern
      year month day hour minute second fractionalseconds totalseconds date time now totaloffsetminutes
      mindatetime maxdatetime round floor ceiling cast isof any all geo distance intersects
    ].freeze
    SPECIAL_LITERALS = %w[INF NaN].freeze

    Result = Struct.new(:expression, :notes, :errors)

    module_function

    # Field names an expression refers to (navigation paths give their first segment)
    def field_names(expr)
      text = expr.gsub(STRING_LITERAL) { |s| " " * s.length }
      lambda_vars = text.scan(/([A-Za-z_]\w*)\s*:/).flatten
      names = []
      text.scan(/(?<![\w.\/])[A-Za-z_]\w*/) do |token|
        after = Regexp.last_match.post_match
        next if after.match?(/\A\s*[(:.]/)              # function call, lambda variable, or geo.xxx
        next if KEYWORDS.include?(token) || SPECIAL_LITERALS.include?(token)
        next if lambda_vars.include?(token)
        names << token
      end
      names.uniq
    end

    # Does the resource have every field (or navigation property) the expression names?
    def applies_to?(resource, expr)
      known = known_names(resource)
      field_names(expr).all? { |n| known.include?(n) }
    rescue StandardError
      false
    end

    def known_names(resource)
      resource.properties.map(&:name) + resource.expandable.map(&:name)
    end

    # Standing filters that apply to this resource's queries
    def applicable(resource)
      filters = Array(resource.client.respond_to?(:mls_filters) && resource.client.mls_filters)
      filters.select { |f| applies_to?(resource, f) }
    end

    # AND the standing filters onto a query's own $filter
    def combine(base, filters)
      parts = filters.map { |f| group(f) }
      parts.unshift(group(base)) unless base.to_s.strip.empty?
      parts.join(" and ")
    end

    # Parenthesize an expression that has a top-level "or", so ANDing it keeps its meaning
    def group(expr)
      top_level_or?(expr) ? "(#{expr})" : expr
    end

    def top_level_or?(expr)
      depth = 0
      text = expr.gsub(STRING_LITERAL) { |s| "x" * s.length }
      text.scan(/\(|\)|\bor\b/i) do |t|
        case t
        when "(" then depth += 1
        when ")" then depth -= 1
        else return true if depth.zero?
        end
      end
      false
    end

    # Check an expression against a resource's metadata. Fixes what it safely can (field-name
    # case, an enum value given by its display name) and reports the rest as errors.
    def check(resource, expr)
      expr = expr.to_s.strip
      notes = []
      errors = []
      return Result.new(expr, notes, ["The filter is empty"]) if expr.empty?

      errors << "Unbalanced quotes" if expr.gsub(STRING_LITERAL, "").include?("'")
      errors << "Unbalanced parentheses" unless balanced?(expr)
      return Result.new(expr, notes, errors) if errors.any?

      names = field_names(expr)
      errors << "The filter doesn't name any field, e.g. OriginatingSystemName eq 'CRMLS'" if names.empty?

      known = known_names(resource)
      names.each do |name|
        next if known.include?(name)

        if (fixed = known.find { |k| k.casecmp?(name) })
          expr = replace_name(expr, name, fixed)
          notes << "Changed #{name} to #{fixed} (field names are case-sensitive)"
        else
          hint = DidYouMean::SpellChecker.new(dictionary: known).correct(name).first(3)
          errors << "#{resource.name} has no field named #{name}" + (hint.any? ? ". Did you mean #{hint.join(', ')}?" : "")
        end
      end

      expr = check_enum_values(resource, expr, notes, errors) if errors.empty?
      Result.new(expr, notes, errors)
    end

    def balanced?(expr)
      depth = 0
      expr.gsub(STRING_LITERAL, "").each_char do |c|
        depth += 1 if c == "("
        depth -= 1 if c == ")"
        return false if depth.negative?
      end
      depth.zero?
    end

    # Replace a field name outside quoted literals
    def replace_name(expr, from, to)
      expr.split(/(#{STRING_LITERAL})/o).map.with_index do |part, i|
        i.odd? ? part : part.gsub(/(?<![\w.\/])#{Regexp.escape(from)}(?!\w)/, to)
      end.join
    end

    # Field eq/ne/has 'Value' on an enum field: the value must be one of the enum's members
    def check_enum_values(resource, expr, notes, errors)
      expr.gsub(/\b([A-Za-z_]\w*)(\s+(?:eq|ne|has)\s+)((?:[A-Za-z_][\w.]*)?)'((?:[^']|'')*)'/) do
        match = Regexp.last_match
        field, op, type_prefix, value = match[1], match[2], match[3], match[4].gsub("''", "'")
        property = resource.property(field)
        members = property&.enum&.members || []
        next match[0] if members.empty?

        names = members.map(&:name)
        next match[0] if names.include?(value)

        member = members.find { |m| m.annotation && m.annotation == value } ||
                 members.find { |m| m.name.casecmp?(value) || m.annotation.to_s.casecmp?(value) }
        if member
          notes << "Changed #{field} value '#{value}' to '#{member.name}' (the value the MLS expects)"
          "#{field}#{op}#{type_prefix}'#{member.name.gsub("'", "''")}'"
        else
          labels = members.map { |m| m.annotation || m.name }
          hint = DidYouMean::SpellChecker.new(dictionary: labels).correct(value).first(3)
          errors << "'#{value}' isn't a value of #{field}." +
                    (hint.any? ? " Did you mean #{hint.map { |h| "'#{h}'" }.join(', ')}?" : "") +
                    " Run 'reso_cli filter values #{field}' to see the choices."
          match[0]
        end
      end
    end
  end
end

# Each client carries its MLS's standing filters...
ResoTransport::Client.attr_accessor :mls_filters

# ...and every query built from it adds the ones that apply to its resource
module ResoCli
  module MlsFilterQuery
    def compile_params
      params = super
      filters = MlsFilters.applicable(resource)
      return params if filters.empty?

      params.merge("$filter" => MlsFilters.combine(params["$filter"], filters))
    end
  end
end
ResoTransport::Query.prepend(ResoCli::MlsFilterQuery)
