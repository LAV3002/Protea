# frozen_string_literal: true

require 'json'

module Plod
  module Backend
    module Gem5Simobject
      def self.generate(model)
        name = model.fetch(:python_type)
        base_module, _, base_class = model.fetch(:python_base).rpartition('.')
        parameters = model.fetch(:params).map do |param|
          "    #{param.fetch(:name)} = Param.#{param.fetch(:type)}(" \
            "#{param.fetch(:value)}, #{JSON.generate(param.fetch(:description))})\n"
        end
        <<~PYTHON + parameters.join
          from #{base_module} import #{base_class}
          from m5.params import Param


          class #{name}(#{base_class}):
              type = "#{name}"
              cxx_class = "#{model.fetch(:cxx_class)}"
              cxx_header = "#{model.fetch(:wrapper_header)}"
        PYTHON
      end
    end
  end
end
