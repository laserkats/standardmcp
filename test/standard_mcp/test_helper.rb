require File.expand_path('../test_app', __FILE__)

require "minitest/autorun"
require 'factory_bot'
require 'faker'
require 'byebug'
require 'mocha/minitest'
require 'minitest/reporters'

Minitest::Reporters.use! Minitest::Reporters::SpecReporter.new

ActiveSupport.test_order = :random

FactoryBot.definition_file_paths = [File.expand_path('../test_app/test', __FILE__)]
FactoryBot.find_definitions

class ActiveSupport::TestCase
  include ActiveRecord::TestFixtures
  include FactoryBot::Syntax::Methods

  self.use_transactional_tests = true

  # A callback, so it runs before the `setup` blocks of the test classes and
  # they can change the configuration.
  setup do
    @routes ||= TestApplication.routes
    StandardMCP.reset_config!
  end

  def connection
    ActiveRecord::Base.connection
  end
end

# What a test's own controller renders and accepts. A Policy is shared by
# every controller of a model, so a test can't nest one in a throwaway
# controller; instead the controller's class gets its own map of Policies
# (StandardAPI's standard_api_policies), which its subclasses and the records
# it includes use. +body+ is the Policy's, declared on a subclass of the
# model's own Policy (+parent+), so it only says what differs:
#
#   class NarrowController < PropertiesController
#     TestPolicies.use(self, Property) do
#       attribute :size, filterable: [:gt]
#     end
#   end
module TestPolicies
  def self.use(controller, model, parent = "#{model.name}Policy".constantize, &body)
    policy = Class.new(parent, &body)
    controller.standard_api_policies = controller.standard_api_policies.merge(model.model_name.singular => policy).freeze
    policy
  end
end
