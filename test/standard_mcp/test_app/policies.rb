# = Policies
#
# What each model renders, accepts and can be queried by (StandardAPI 9). Each
# is declared by name (<Model>Policy), so every controller of the model, and a
# test's throwaway controller, shares it.

class AccountPolicy < StandardAPI::Policy
  attributes :id, :name, :status, :notes, :created_at, :updated_at
  attributes :id, :name, :created_at, orderable: true
  attributes :id, :name, :status, :notes, :created_at, :updated_at, filterable: true
  attributes :name, :status, :notes, writable: true

  association :properties, filterable: true
end

class PropertyPolicy < StandardAPI::Policy
  attributes :id, :account_id, :name, :size, :description, :kind, :available, :built_on,
    :listed_at, :rent, :tags, :metadata, :created_at, :updated_at
  attributes :id, :name, :size, :created_at, orderable: true
  attributes :id, :account_id, :name, :kind, :size, :description, :available, :built_on,
    :listed_at, :rent, :tags, :metadata, :created_at, :updated_at, filterable: true
  attributes :account_id, :name, :kind, :size, :description, :available, :built_on, :rent, writable: true

  association :account, filterable: true
  association :photos, filterable: true, writable: true
end

# What a test's controller of properties uses (TestPolicies.use) for an
# attribute that depends on the where. A list scoped to an account (the where
# names account_id) also has the name of that account, which only makes sense
# there. The key reads params[:where] as an app's would. It isn't filterable
# here (a test makes it so). Not PropertyPolicy itself: a Policy that reads the
# request varies by requester, which takes `required` out of the read schema.
class ScopedPropertyPolicy < PropertyPolicy
  attributes_for :account_scoped do |scoped|
    next unless scoped

    attribute :account_name, :string, comment: 'Name of the account the list is for.',
      value: -> { record.account&.name }
  end

  private

  def account_scoped
    where = params[:where]
    Array.wrap(where).any? { |part| part.respond_to?(:key?) && part.key?(:account_id) }
  end
end

# internal_path is left out: it's never rendered, filtered on or written.
class PhotoPolicy < StandardAPI::Policy
  attributes :id, :property_id, :format, :caption, :created_at, :updated_at
  attribute :id, orderable: true
  attributes :id, :property_id, :format, :caption, :created_at, :updated_at, filterable: true
  attributes :property_id, :format, :caption, writable: true

  association :property, filterable: true
end

class ContactPolicy < StandardAPI::Policy
  attributes :id, :account_id, :name, :email, :role, :age, :created_at, :updated_at
  attributes :id, :name, orderable: true
  attributes :id, :account_id, :name, :email, :role, :age, :created_at, :updated_at, filterable: true
  attributes :account_id, :name, :email, :role, :age, writable: true

  association :account, filterable: true
end
