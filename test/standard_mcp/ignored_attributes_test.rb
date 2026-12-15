require 'standard_mcp/test_helper'

class IgnoredNestedController < ApplicationController
  def self.model
    Property
  end

  TestPolicies.use(self, Property) do
    association :account, writable: true
  end
end

# A big property's size can't be changed.
class IgnoredSizeController < ApplicationController
  def self.model
    Property
  end

  TestPolicies.use(self, Property) do
    attribute :size, writable: { unless: -> { record&.persisted? && record.size.to_i > 100 } }
  end
end

class IgnoredAttributesTest < ActiveSupport::TestCase

  def controller(klass = PropertiesController)
    request = ActionDispatch::Request.new(Rack::MockRequest.env_for('/mcp'))
    StandardMCP::Registry.controller_for(klass, request)
  end

  def ignored(submitted, record = nil, klass = PropertiesController)
    StandardMCP::IgnoredAttributes.for(controller(klass), klass.model, record, submitted)
  end

  test "keys the Policy makes writable, and the nested association and its ids, are not ignored" do
    assert_empty ignored({ 'name' => 'x', 'size' => 1, 'account_id' => 1, 'photos' => [], 'photo_ids' => [1] })
  end

  test "other keys are reported" do
    assert_equal %w[created_at nope], ignored({ 'name' => 'x', 'created_at' => 'y', 'nope' => 1 })
  end

  test "nested keys are reported with the path of the association" do
    assert_equal %w[photos.internal_path], ignored({ 'photos' => [{ 'id' => 1, 'caption' => 'a', 'internal_path' => 'x' }, { 'format' => 'png' }] })
    assert_equal %w[photos.nope photos.created_at],
      ignored({ 'photos' => [{ 'nope' => 1 }, { 'created_at' => 'x' }] })
  end

  test "the same key is reported once" do
    assert_equal %w[photos.nope], ignored({ 'photos' => [{ 'nope' => 1 }, { 'nope' => 2 }] })
  end

  test "values that are not records are left to StandardAPI" do
    assert_empty ignored({ 'photos' => 'x' })
    assert_empty ignored({ 'photos' => ['x', nil] })
    assert_empty ignored('x')
    assert_empty ignored(nil)
  end

  test "a nested belongs_to or has_one is judged like a collection" do
    ignored = ignored({ 'account' => { 'id' => 1, 'name' => 'x', 'nope' => 1 }, 'account_id' => 1, 'photos' => [] },
      nil, IgnoredNestedController)

    assert_equal %w[account.nope], ignored
  end

  test "the Policy is asked about the record given" do
    seen = []
    PropertyPolicy.any_instance.stubs(:writable_attributes).with { |record| seen << record; true }.returns({ 'name' => { kind: :scalar } })
    property = Property.new

    assert_equal %w[size], ignored({ 'name' => 'x', 'size' => 1 }, property)
    assert_equal [property], seen.uniq
  end

  test "a writable condition that reads the record decides for that record" do
    big = create(:property, size: 1000)

    assert_empty ignored({ 'size' => 1 }, Property.new, IgnoredSizeController)
    assert_equal %w[size], ignored({ 'size' => 1 }, big, IgnoredSizeController)
  end

  test "a Policy that fails yields nothing rather than failing the write" do
    PropertyPolicy.any_instance.stubs(:writable_attributes).raises(RuntimeError)

    assert_empty ignored({ 'name' => 'x', 'nope' => 1 })
  end

end
