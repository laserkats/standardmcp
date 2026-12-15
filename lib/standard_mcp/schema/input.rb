module StandardMCP
  module Schema
    # JSON Schema for a tool's arguments, derived from what StandardAPI would
    # accept for the caller: the model's columns, and what its Policy makes
    # orderable and includable, resolved on a controller bound to the request.
    # Database comments become descriptions so the model can read the schema
    # as documentation of the domain.
    #
    # Schemas are built per call and never memoized: they depend on the
    # caller, and on the database, which can change under a dev reload.
    module Input
      ACTIONS = %i[index show create update destroy calculate].freeze

      # json_schema_for_type lives in a helper module meant for views.
      TYPES = Object.new.extend(StandardAPI::Helpers)
      private_constant :TYPES

      # The operators are documented here once rather than on every column's
      # filter; the filter definitions only enforce them.
      WHERE_DESCRIPTION = <<~TEXT.squish.freeze
        Filter records. Each key is a column, or an included association to filter on its columns; all keys must match.
        Every column takes an operator object, e.g. {"size": {"gte": 1000}}, {"kind": {"in": ["office", "retail"]}},
        {"name": {"eq": null}} for is null, {"name": {"not": null}} for is not null.
        Operators by column type:
        numbers, dates and strings: eq, not, in, not_in, gt, gte, lt, lte;
        strings also: like (case-sensitive SQL pattern, % matches any run of characters), ilike (case-insensitive pattern),
        ts_match (Postgres to_tsquery syntax, or [query, language]);
        booleans: eq, not;
        enums, uuids and other types: eq, not, in, not_in;
        array columns: eq, not, contains, contained_by, overlaps, excludes;
        json: eq and not (null only), contains, contained_by, has_key, has_keys, has_any_key;
        ranges: eq, not, contains, contained_by, overlaps;
        geometry: eq, contains, within, intersects, overlaps.
        To combine filters, pass an array alternating filters with "AND" or "OR", e.g. [{...}, "OR", {...}];
        it is evaluated left to right with no precedence.
      TEXT

      class << self
        # +controller+ is an instance from Registry.controller_for, so the
        # Policies are asked for the caller. Returns a String-keyed Hash.
        def for(controller, action)
          action = action.to_sym
          case action
          when :index then index(controller)
          when :show then show(controller)
          when :calculate then calculate(controller)
          when :create, :update then write(controller, action)
          when :destroy then destroy(controller)
          else
            raise ArgumentError, "Unknown action #{action.inspect}. Valid actions: #{ACTIONS.map(&:inspect).join(', ')}"
          end
        end

        # The includes the caller may request, as a String-keyed tree one level
        # deep ({ 'account' => {}, 'photos' => {} }): the associations and
        # computed methods the model's Policy declares, less those a condition
        # hides from the model. What can be included of an included record is
        # up to its own Policy, which StandardAPI checks.
        def includes(controller, model = controller.class.model)
          policy = controller.record_policy(model)
          declared = policy.policy ? policy.policy.declared_includes : {}

          declared.each_with_object({}) do |(name, options), tree|
            next if options[:attribute] || !policy.include?(name)

            tree[name.to_s] = {}
          end
        end

        # What the caller may order by: Strings, and Hashes for ordering
        # through an association ({ 'account' => ['name'] }), which StandardAPI
        # allows one association deep and checks against the associated
        # model's Policy. The model's `required_orders` are orderable too.
        def orders(controller, model = controller.class.model, depth = 1)
          policy = controller.record_policy(model)

          (policy.orderable | policy.required_orders).filter_map do |name|
            name = name.to_s
            reflection = model.reflect_on_association(name)
            next name unless reflection
            next if reflection.polymorphic? || depth.zero?

            klass = klass_for(reflection)
            { name => orders(controller, klass, depth - 1) } if klass
          end
        end

        # Column and association names the model's Policy doesn't render for
        # the caller: never declared, or hidden from the model by a condition.
        # A model with no Policy renders nothing.
        def hidden(controller, model)
          return [] if model.nil?

          policy = controller.record_policy(model)
          shown = policy.policy ? policy.attributes.map { |definition| definition[:name].to_s } : []
          associations = model.reflect_on_all_associations.map { |reflection| reflection.name.to_s }

          (model.column_names - shown) + associations.reject { |name| policy.include?(name) }
        end

        # The columns of +model+ a calculate may aggregate or group by:
        # StandardAPI takes only those its Policy makes filterable.
        def calculable_columns(controller, model)
          permits = Query.permits(controller, model)
          model.columns.select { |column| permits.key?(column.name) }
        end

        private

        def index(controller)
          model = controller.class.model
          tree = includes(controller)
          permit = orders(controller)
          defs = {}
          properties = { 'where' => where_property(controller, model, tree, defs) }
          if permit.any?
            if deep?
              defs['direction'] = direction_schema
              properties['order'] = {
                'type' => 'object',
                'properties' => order_properties(model, permit),
                'additionalProperties' => false,
                'description' => 'Sort order, keyed by column. Keys apply in the order given.'
              }
            else
              properties['order'] = order_property(controller)
            end
          end
          properties['include'] = include_property(controller, model, tree) if tree.any?
          properties['limit'] = limit_schema(controller)
          properties['offset'] = { 'type' => 'integer', 'minimum' => 0, 'description' => 'Number of records to skip.' }
          properties['distinct'] = {
            'type' => 'boolean',
            'description' => 'Remove duplicate records.'
          }

          root(properties, [], defs)
        end

        def show(controller)
          model = controller.class.model
          tree = includes(controller)
          properties = { 'id' => id_schema(model) }
          properties['include'] = include_property(controller, model, tree) if tree.any?

          root(properties, ['id'])
        end

        def calculate(controller)
          model = controller.class.model
          defs = {}
          properties = { 'where' => where_property(controller, model, includes(controller), defs) }

          if deep?
            columns = calculable_columns(controller, model)
            properties['select'] = select_schema(columns)
            properties['group_by'] = {
              'enum' => columns.reject { |c| ungroupable?(c) }.map(&:name),
              'description' => 'Column to group by; the result is then keyed by its value. Takes a single aggregate in select.'
            }
          else
            properties['select'] = loose_select_schema(controller)
            properties['group_by'] = {
              'type' => 'string',
              'description' => 'Attribute to group by; the result is then keyed by its value. Takes a single aggregate in select.'
            }
          end

          # StandardAPI builds the grouped result with Hash[[key, value], ...],
          # so a second aggregate raises (a 500) instead of failing validation.
          root(properties, ['select'], defs).merge(
            'if' => { 'required' => ['group_by'] },
            'then' => { 'properties' => { 'select' => {
              'maxItems' => 1,
              'items' => { 'maxProperties' => 1 }
            } } }
          )
        end

        # The record goes under its singular name, which is the key StandardAPI
        # requires (`params.require(:property)`); an update also names the
        # record to change.
        def write(controller, action)
          model = controller.class.model
          tree = includes(controller)
          key = model.model_name.singular
          properties = {}
          properties['id'] = id_schema(model) if action == :update
          properties[key] = deep? ? Attributes.schema(controller, model, action) : loose_record_schema(controller, model, action)
          properties['include'] = include_property(controller, model, tree) if tree.any?

          root(properties, action == :update ? ['id', key] : [key])
        end

        def destroy(controller)
          root({ 'id' => id_schema(controller.class.model, one: true) }, ['id'])
        end

        def root(properties, required, defs = {})
          schema = { 'type' => 'object', 'properties' => properties, 'required' => required, 'additionalProperties' => false }
          schema['$defs'] = defs if defs.any?
          schema
        end

        def deep?
          StandardMCP.config.deep_input_schema?
        end

        # --- shallow properties: loose objects and a pointer to the describe
        # tools, so no key or attribute list is in tools/list

        # " Orderable keys: describe_query {...}." (or nothing without the
        # describe tools), for a description that ends with what it points to.
        def pointer(controller, label, tool)
          call = Description.describe_call(controller, tool)
          " #{label}: #{call}." if call
        end

        def order_property(controller)
          {
            'type' => 'object',
            'description' => 'Sort order keyed by attribute, applied in the order given: "asc" or "desc", ' \
              'or {"asc": "nulls_first"} / {"desc": "nulls_last"} to place NULLs.' +
              pointer(controller, 'Orderable keys', 'describe_query').to_s
          }
        end

        def include_property(controller, model, tree)
          return include_schema(model, tree) if deep?

          name = tree.keys.first
          {
            'type' => 'object',
            'description' => "Associations to embed in each record, e.g. {\"#{name}\": {}}; nest to include deeper, " \
              "e.g. {\"#{name}\": {\"<association>\": {}}}, which is checked against the associated resource." +
              pointer(controller, 'Includable associations', 'describe_query').to_s
          }
        end

        def loose_select_schema(controller)
          {
            'type' => 'array',
            'minItems' => 1,
            'items' => { 'type' => 'object', 'minProperties' => 1 },
            'description' => 'Aggregates to compute, e.g. [{"count": "*"}, {"maximum": "size"}, {"count": {"distinct": "name"}}].' +
              pointer(controller, 'Attribute names', 'describe_attributes').to_s
          }
        end

        def loose_record_schema(controller, model, action)
          schema = {
            'type' => 'object',
            'description' => "The #{model.model_name.human.downcase}'s attributes." +
              pointer(controller, 'Writable and required attributes', 'describe_attributes').to_s
          }
          schema['minProperties'] = 1 if action == :update
          schema
        end

        # --- where

        # The `where` property for the configured depth. In deep mode the typed
        # filter is registered in +defs+ (the property refers to it).
        def where_property(controller, model, tree, defs)
          return Where.schema(controller) unless deep?

          defs['where'] = where_object(controller, model, tree, defs)
          where_schema
        end

        # A filter, or an AND/OR sequence of filters. The filter lives in
        # $defs so the sequence can refer back to it.
        def where_schema
          {
            'description' => WHERE_DESCRIPTION,
            'anyOf' => [
              { '$ref' => '#/$defs/where' },
              {
                'type' => 'array',
                'minItems' => 1,
                'items' => { 'anyOf' => [{ '$ref' => '#/$defs/where' }, { 'enum' => %w[AND OR] }] }
              }
            ]
          }
        end

        # +depth+ is how many association levels may still nest below this
        # model (Configuration#where_depth at the top).
        #
        # Only what the model's Policy makes filterable is offered: the
        # columns (with the operators it lists for them), `filter_on` filters
        # (untyped), and an association that is filterable and includable.
        def where_object(controller, model, tree, defs, depth = StandardMCP.config.where_depth.to_i)
          permits = Query.permits(controller, model)
          properties = {}

          model.columns.each do |column|
            next unless permits.key?(column.name)

            properties[column.name] = column_filter(controller, model, column, defs, permits[column.name])
          end

          permits.each_key do |name|
            properties[name] = {} if model.filters.key?(name) && !properties.key?(name)
          end

          tree.each do |name, subtree|
            break unless depth > 0

            reflection = model.reflect_on_association(name)
            klass = klass_for(reflection)
            next if klass.nil? || reflection.polymorphic? || properties.key?(name) || !permits.key?(name)

            description = association_description(model, reflection)
            object = where_object(controller, klass, subtree, defs, depth - 1)
            properties[name] = description ? { 'description' => description }.merge(object) : object
          end

          { 'type' => 'object', 'properties' => properties, 'additionalProperties' => false }
        end

        # A belongs_to column's comment describes the relation better than the
        # target table's; collections and throughs have no FK on this table.
        def association_description(model, reflection)
          fk = Description.column(model, reflection.foreign_key) if reflection.belongs_to?
          fk || Description.table(klass_for(reflection))
        end

        # nil for a reflection whose class doesn't exist (or no reflection).
        def klass_for(reflection)
          reflection&.klass
        rescue NameError
          nil
        end

        # Every column takes only an operator object; activerecord-filter's
        # shorthands (scalar, list, null, bare true/false) are sugar for it and
        # are left out so there is one shape to learn. The filters for columns
        # of the same type are identical apart from the comment, so they are
        # shared through $defs (one per type, e.g. integer_filter). An enum
        # column instead gets its own filter with the values inline.
        #
        # +permitted+ is what the Policy's `filterable` allows on the column:
        # :all, or the operators it lists, which the filter is narrowed to (a narrowed
        # filter is shared only with columns narrowed the same way).
        def column_filter(controller, model, column, defs, permitted = :all)
          schema = {}
          comment = Description.column(model, column.name)
          schema['description'] = comment if comment

          values = allowed_values(model, column)
          if values
            filter = enum_filter(values)
            filter['properties'] = narrow(controller, filter['properties'], permitted)
            return schema.merge(filter)
          end

          kind = column_kind(column)
          value = value_schema(column)
          filter = type_filter(kind, value, controller, permitted)
          schema.merge('$ref' => "#/$defs/#{define(defs, filter_name(kind, column, value), filter)}")
        end

        # +operators+ (name => value schema) held to the Policy's list.
        def narrow(controller, operators, permitted)
          operators.slice(*Query.allowed_operators(controller, operators.keys, permitted))
        end

        # The operators (String-keyed, each mapped to the schema of its value) a
        # column accepts: what column_filter enforces in deep mode and
        # Schema::Where checks calls against in shallow mode.
        def column_operators(model, column)
          values = allowed_values(model, column)
          return enum_filter(values)['properties'] if values

          operators(column_kind(column), value_schema(column))
        end

        # Equality and membership only; comparing or pattern matching an enum
        # would be meaningless.
        def enum_filter(values)
          list = { 'type' => 'array', 'items' => { 'enum' => values } }
          nullable = { 'enum' => values + [nil] }

          {
            'type' => 'object',
            'additionalProperties' => false,
            'minProperties' => 1,
            'properties' => { 'eq' => nullable, 'not' => nullable, 'in' => list, 'not_in' => list }
          }
        end

        # integer_filter, string_filter, date_filter, datetime_filter,
        # string_array_filter, json_filter, ...
        def filter_name(kind, column, value)
          label = case value['format']
          when 'date' then 'date'
          when 'date-time' then 'datetime'
          else value['type']
          end

          case kind
          when :text then 'string_filter'
          when :array then "#{label || 'any'}_array_filter"
          when :ordered then "#{label}_filter"
          when :other then "#{column.type}_filter"
          else "#{kind}_filter"
          end
        end

        def type_filter(kind, value, controller = nil, permitted = :all)
          properties = operators(kind, value)
          properties = narrow(controller, properties, permitted) unless permitted == :all
          { 'type' => 'object', 'additionalProperties' => false, 'minProperties' => 1, 'properties' => properties }
        end

        # [type, 'null'] in place of an anyOf with a null branch. A value
        # without a type already allows null.
        def nullable(value)
          value['type'].is_a?(String) ? value.merge('type' => [value['type'], 'null']) : value
        end

        # Registers +schema+ under +name+ (or +name+_2, ... when a different
        # schema already holds it, e.g. two column types sharing a label) and
        # returns the name used.
        def define(defs, name, schema)
          candidate = name
          suffix = 1
          while defs.key?(candidate) && defs[candidate] != schema
            suffix += 1
            candidate = "#{name}_#{suffix}"
          end
          defs[candidate] = schema
          candidate
        end

        # The activerecord-filter operators that make sense for a kind of
        # column (predicate_builder_extension.rb, expand_filter_for_arel_attribute).
        # Only canonical names are listed; it also accepts aliases such as
        # equal_to, neq and gteq.
        # Documented once, in WHERE_DESCRIPTION.
        def operators(kind, value)
          nullable = nullable(value)
          list = { 'type' => 'array', 'items' => value }
          equality = { 'eq' => nullable, 'not' => nullable }
          membership = { 'in' => list, 'not_in' => list }
          comparison = { 'gt' => value, 'gte' => value, 'lt' => value, 'lte' => value }

          case kind
          when :boolean
            equality
          when :ordered
            equality.merge(membership, comparison)
          when :text
            equality.merge(membership, comparison,
              'like' => { 'type' => 'string' },
              'ilike' => { 'type' => 'string' },
              'ts_match' => {
                'anyOf' => [{ 'type' => 'string' }, { 'type' => 'array', 'items' => { 'type' => 'string' }, 'minItems' => 1, 'maxItems' => 2 }]
              })
          when :array
            # eq and not compare whole arrays: a scalar is not cast (only the
            # bare shorthand wraps it), so every operator takes a list.
            whole = { 'type' => %w[array null], 'items' => value }
            { 'eq' => whole, 'not' => whole, 'contains' => list, 'contained_by' => list,
              'overlaps' => list, 'excludes' => list }
          when :json
            keys = { 'type' => 'array', 'items' => { 'type' => 'string' } }
            # eq and not take null only (is null / is not null).
            { 'eq' => { 'type' => 'null' }, 'not' => { 'type' => 'null' }, 'contains' => {}, 'contained_by' => {},
              'has_key' => { 'type' => 'string' }, 'has_keys' => keys, 'has_any_key' => keys }
          when :range
            { 'eq' => {}, 'not' => {}, 'contains' => {}, 'contained_by' => {}, 'overlaps' => {} }
          when :geometry
            shape = { 'anyOf' => [{ 'type' => 'string' }, { 'type' => 'object' }] }
            { 'eq' => shape, 'contains' => shape, 'within' => shape, 'intersects' => shape, 'overlaps' => shape }
          else
            equality.merge(membership)
          end
        end

        def column_kind(column)
          sql_type = column.sql_type.to_s.downcase
          return :array if column.array
          return :geometry if sql_type.start_with?('geometry')
          return :range if sql_type.end_with?('range')

          type_kind(column.type)
        end

        # The kind of an attribute type (a name such as 'integer', or a Symbol),
        # which picks its operators.
        def type_kind(type, array = false)
          return :array if array

          case type.to_s
          when 'json', 'jsonb', 'hstore' then :json
          when 'boolean' then :boolean
          when 'string', 'text', 'citext' then :text
          when 'integer', 'bigint', 'float', 'decimal', 'date', 'datetime', 'time', 'timestamp', 'timestamptz' then :ordered
          else :other
          end
        end

        # The JSON type of one value of the column, from its SQL type, or its
        # ActiveRecord type when the SQL type isn't one listed here.
        def value_schema(column)
          without_uuid((sql_type_schema(column.sql_type) || fallback_type(column)).transform_keys(&:to_s))
        end

        # The JSON type of a SQL type, as StandardAPI 8's json_column_schema
        # gave it (9 types definitions instead, by their ActiveModel type, and
        # gives a decimal as a number or a string, which a filter can't
        # compare). nil for a type not listed.
        def sql_type_schema(sql_type)
          case sql_type.to_s.downcase
          when 'binary', 'bytea', 'blob' then { type: 'string', contentMediaType: 'application/octet-stream' }
          when 'duration' then { type: 'string', format: 'duration' }
          when 'text', 'inet', 'ltree', /\A(?:character varying|varchar)(\(\d+\))?$/ then { type: 'string' }
          when 'json', 'jsonb', 'hstore' then { type: 'object' }
          when 'smallint', 'bigint', /\Ainteger(\(\d+\))?$/ then { type: 'integer' }
          when 'datetime', 'time', 'time without time zone', /\Adatetime(\(\d+\))?$/, /\Atimestamp(\(\d+\))? without time zone/
            { type: 'string', format: 'date-time' }
          when 'date' then { type: 'string', format: 'date' }
          when 'double precision', 'float', /\Adecimal(\(\d+(,\d+)?\))?\z/, /\Anumeric(\(\d+(,\d+)?\))?/ then { type: 'number' }
          when 'boolean' then { type: 'boolean' }
          when 'uuid' then { type: 'string', format: 'uuid' }
          when /\Ageometry/ then { type: 'string', contentMediaType: 'application/octet-stream' }
          end
        end

        # The `format: uuid` StandardAPI gives a uuid is left out: an app's typed
        # ids (Intel's) have no dashes, so the format would reject real values.
        def without_uuid(schema)
          schema['format'] == 'uuid' ? schema.except('format') : schema
        end

        # "string", "string[]", or "office|retail" for an enum column.
        def column_label(model, column)
          values = allowed_values(model, column)
          return values.join('|') if values

          column.array ? "#{column.type}[]" : column.type.to_s
        end

        # --- definitions (Schema::Definitions entries), for attributes that
        # needn't be columns

        # The column a definition names, nil for an attribute that has none.
        def definition_column(model, definition)
          model&.columns_hash&.[](definition['name'])
        end

        # A real column keeps its sql_type checks (geometry, ranges); anything
        # else goes by the definition's type.
        def definition_kind(model, definition)
          column = definition_column(model, definition)
          column ? column_kind(column) : type_kind(definition['type'], definition['array'])
        end

        # The values the attribute is limited to: the definition's enum, or an
        # AR enum or inclusion validator of its column.
        def definition_enum(model, definition)
          values = definition['enum'].presence
          column = definition_column(model, definition)
          values || (allowed_values(model, column) if column)
        end

        # The JSON type of one value of the attribute: the column's for a real
        # column, else StandardAPI's mapping of the definition's type.
        def definition_value_schema(model, definition)
          column = definition_column(model, definition)
          return value_schema(column) if column

          without_uuid(TYPES.json_schema_for_type(definition['type'].to_s).transform_keys(&:to_s))
        end

        # The operators (each mapped to the schema of its value) the attribute
        # accepts.
        def definition_operators(model, definition)
          values = definition_enum(model, definition)
          return enum_filter(values)['properties'] if values

          operators(definition_kind(model, definition), definition_value_schema(model, definition))
        end

        def fallback_type(column)
          scalar_schema(column.type)
        end

        # The JSON type of an ActiveRecord type (a symbol such as :integer).
        def scalar_schema(type)
          case type
          when :integer, :bigint then { type: 'integer' }
          when :float, :decimal then { type: 'number' }
          when :boolean then { type: 'boolean' }
          when :string, :text, :citext, :uuid, :inet then { type: 'string' }
          when :date then { type: 'string', format: 'date' }
          when :datetime, :time, :timestamp, :timestamptz then { type: 'string', format: 'date-time' }
          else {}
          end
        end

        def allowed_values(model, column)
          if model.type_for_attribute(column.name).is_a?(ActiveRecord::Enum::EnumType)
            return model.defined_enums.fetch(column.name).keys
          end

          model.validators_on(column.name.to_sym).each do |validator|
            next unless validator.is_a?(ActiveModel::Validations::InclusionValidator)
            next if validator.options[:if] || validator.options[:unless] || validator.options[:on]

            values = validator.options[:in] || validator.options[:within]
            return values.as_json if values.is_a?(Array)
          end
          nil
        end

        # --- order

        def order_properties(model, permit)
          permit.each_with_object({}) do |entry, properties|
            if entry.is_a?(Hash)
              entry.each { |name, sub| properties[name] = nested_order(model, name, sub) }
            else
              properties[entry] = { '$ref' => '#/$defs/direction' }
              comment = Description.column(model, entry)
              properties[entry]['description'] = comment if comment
            end
          end
        end

        # Ordering through an association: { 'account' => { 'name' => 'asc' } }.
        def nested_order(model, name, sub)
          reflection = model.reflect_on_association(name)
          description = association_description(model, reflection)
          schema = description ? { 'description' => description } : {}
          schema.merge(
            'type' => 'object',
            'properties' => order_properties(klass_for(reflection), sub),
            'additionalProperties' => false
          )
        end

        def direction_schema
          {
            'description' => 'asc or desc, or {"asc": "nulls_first"} / {"desc": "nulls_last"} to place NULLs.',
            'anyOf' => [
              { 'enum' => %w[asc desc] },
              {
                'type' => 'object',
                'properties' => {
                  'asc' => { 'enum' => %w[nulls_first nulls_last] },
                  'desc' => { 'enum' => %w[nulls_first nulls_last] }
                },
                'additionalProperties' => false,
                'minProperties' => 1,
                'maxProperties' => 1
              }
            ]
          }
        end

        # --- include

        def include_schema(model, tree)
          {
            'type' => 'object',
            'properties' => include_properties(model, tree),
            'additionalProperties' => false,
            'description' => 'Associations to load with each record; nest to load deeper, e.g. {"properties": {"photos": {}}}.'
          }
        end

        def include_properties(model, tree)
          tree.each_with_object({}) do |(name, subtree), properties|
            reflection = model&.reflect_on_association(name)
            nested = include_properties(klass_for(reflection), subtree)
            if reflection&.collection?
              nested['limit'] = { 'type' => 'integer', 'minimum' => 1, 'description' => 'Maximum number of associated records.' }
            end

            schema = {
              'anyOf' => [
                { 'const' => true },
                { 'type' => 'object', 'properties' => nested, 'additionalProperties' => false }
              ]
            }
            description = reflection && association_description(model, reflection)
            schema['description'] = description if description
            properties[name] = schema
          end
        end

        # --- limit, id

        # The most a call may ask for is the smaller of the controller's
        # resource_limit and config.max_limit; the default page is held to it.
        def limit_schema(controller)
          maximum = [controller.send(:resource_limit), StandardMCP.config.max_limit].compact.min
          default = controller.send(:default_limit) || StandardMCP.config.default_limit
          default = [default, maximum].min if default && maximum

          schema = { 'type' => 'integer', 'minimum' => 1 }
          schema['maximum'] = maximum if maximum
          schema['default'] = default if default
          schema['description'] = 'Maximum number of records to return.'
          schema
        end

        # +one+ for destroy, which StandardAPI also takes a comma-separated list
        # of ids for; a string id must not be able to name several records.
        def id_schema(model, one: false)
          column = model.columns_hash[model.primary_key] if model.primary_key.is_a?(String)
          type = column ? value_schema(column).slice('type', 'format') : { 'type' => 'string' }
          type['pattern'] = '^[^,]+$' if one && type['type'] == 'string'
          type.merge('description' => "ID of the #{model.model_name.human.downcase}")
        end

        # --- calculate

        def ungroupable?(column)
          %i[json jsonb hstore binary].include?(column.type)
        end

        # The names of the +columns+ each aggregate takes: minimum and maximum
        # the orderable ones, average and sum the numeric ones, count any
        # scalar one. An aggregate no column suits is absent.
        def aggregate_names(columns)
          scalar = columns.reject { |c| c.array || ungroupable?(c) }
          orderable = scalar.select { |c| column_kind(c) == :text || column_kind(c) == :ordered }.reject { |c| c.type == :uuid }
          numeric = scalar.select { |c| %i[integer bigint float decimal].include?(c.type) }

          names = {}
          names['minimum'] = orderable.map(&:name) if orderable.any?
          names['maximum'] = orderable.map(&:name) if orderable.any?
          names['average'] = numeric.map(&:name) if numeric.any?
          names['sum'] = numeric.map(&:name) if numeric.any?
          names['count'] = scalar.map(&:name)
          names
        end

        def select_schema(columns)
          names = aggregate_names(columns)

          functions = {}
          functions['minimum'] = { 'enum' => names['minimum'] } if names['minimum']
          functions['maximum'] = { 'enum' => names['maximum'] } if names['maximum']
          functions['average'] = aggregate_argument(names['average']) if names['average']
          functions['sum'] = aggregate_argument(names['sum']) if names['sum']
          functions['count'] = aggregate_argument(names['count'], star: true)

          {
            'type' => 'array',
            'minItems' => 1,
            'items' => { 'type' => 'object', 'properties' => functions, 'additionalProperties' => false, 'minProperties' => 1 },
            'description' => 'Aggregates to compute, e.g. [{"count": "*"}, {"maximum": "size"}, {"count": {"distinct": "name"}}].'
          }
        end

        # A column name, or {"distinct": column}. Only count takes '*'.
        def aggregate_argument(names, star: false)
          {
            'anyOf' => [
              { 'enum' => star ? names + ['*'] : names },
              {
                'type' => 'object',
                'properties' => { 'distinct' => { 'enum' => names } },
                'required' => ['distinct'],
                'additionalProperties' => false
              }
            ]
          }
        end

        # Shared with Schema::Where, which describes and checks filters with the
        # same tables, and Schema::Attributes, which types the written record.
        public :column_kind, :column_operators, :allowed_values, :klass_for, :association_description,
          :value_schema, :scalar_schema, :nullable, :id_schema, :type_kind, :without_uuid, :definition_kind,
          :definition_enum, :definition_value_schema, :definition_operators, :column_label, :aggregate_names,
          :ungroupable?
      end
    end
  end
end
