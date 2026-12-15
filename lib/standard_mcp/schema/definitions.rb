module StandardMCP
  module Schema
    # The attribute definitions of a model for one where, from StandardAPI's
    # `record_policy(model).attributes` (what the model's Policy declares, as
    # it declares it for the caller), in the shape the describe_query
    # document and the where validation read: String-keyed Hashes.
    #
    # An app makes a definition depend on the where with an `attributes_for`
    # whose key reads `params[:where]`. The Policy is asked on a controller
    # bound to a request whose params hold the where, so it sees what a
    # dispatched call would. The Result keeps that controller, so what is
    # filterable or orderable on the model is asked of it too. A definition
    # that carries `only_in` or `types` (the groups of records that have the
    # attribute, or its type in each) keeps them; describe_query copies them
    # onto the key.
    #
    # Nothing is memoized: every call builds a new controller (the Policy
    # memoizes per controller), so one where's definitions can't reach
    # another's. Build once per describe or validation call and pass the
    # Result around.
    module Definitions
      # +entries+ is an Array of String-keyed Hashes; +controller+ the one
      # bound to the where they were built for.
      Result = Data.define(:entries, :controller) do
        def initialize(entries:, controller: nil)
          super
        end

        def names
          entries.map { |entry| entry['name'] }
        end

        def find(name)
          entries.find { |entry| entry['name'] == name.to_s }
        end
      end

      class << self
        # +controller+ is an instance from Registry.controller_for; only its
        # class and request are used. +where+ is String-keyed, nil for none (an
        # Array alternating filters with "AND"/"OR" is passed as given). A
        # model with no Policy has no definitions.
        def for(controller, model, where)
          bound = bind(controller, where)
          entries = begin
            normalize(bound.record_policy(model).attributes)
          rescue StandardAPI::MissingPolicy
            []
          end

          Result.new(entries: entries, controller: bound)
        end

        # A controller like +controller+ whose params hold +where+.
        def bind(controller, where)
          params = { 'where' => where }.compact
          Registry.controller_for(controller.class, controller.request, params: params)
        end

        # "integer", or "string[]" for an array: how a definition's type reads
        # in the documents. nil for a definition with no type.
        def type_label(definition)
          type = definition['type']
          return if type.nil?

          definition['array'] ? "#{type}[]" : type.to_s
        end

        private

        def normalize(list)
          Array(list).filter_map do |definition|
            entry = definition.to_h.transform_keys(&:to_s)
            entry['name'] = entry['name'].to_s
            entry['type'] = entry['type'].to_s if entry['type']
            entry if entry['name'].present?
          end
        end
      end
    end
  end
end
