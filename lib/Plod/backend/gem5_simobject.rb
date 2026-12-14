# frozen_string_literal: true

require 'json'

module Plod
  module Backend
    module Gem5Simobject
      def self.generate(model)
        name = model.fetch(:python_type)
        base_module, _, base_class = model.fetch(:python_base).rpartition('.')
        parameters = model.fetch(:params).map do |param|
          value = param[:value]
          expression = if param[:inherited]
                         JSON.generate(value)
                       else
                         args = [value, param.fetch(:description)].compact.map { |arg| JSON.generate(arg) }
                         "Param.#{param.fetch(:type)}(#{args.join(', ')})"
                       end
          "    #{param.fetch(:name)} = #{expression}\n"
        end
        helper = model[:python_helper]
        imports = helper ? "\nfrom m5.objects.#{File.basename(helper, '.py')} import generate_plic_device_tree" : ''
        methods = helper ? "\n    def generateDeviceTree(self, state):\n        yield from generate_plic_device_tree(self, state)\n" : ''
        if model[:mmu_type]
          imports += "\nfrom m5.objects.RiscvMMU import RiscvMMU"
          imports += "\nfrom m5.objects.ProteaRiscvWalker import ProteaRiscvWalker"
          parameters << "    walker = ProteaRiscvWalker()\n"
          methods += <<~PYTHON


            class #{model.fetch(:mmu_type)}(RiscvMMU):
                itb = #{name}(entry_type="instruction")
                dtb = #{name}(entry_type="data")
          PYTHON
        end
        <<~PYTHON + parameters.join + methods
          from #{base_module} import #{base_class}
          from m5.params import Param#{imports}


          class #{name}(#{base_class}):
              type = "#{name}"
              cxx_class = "#{model.fetch(:cxx_class)}"
              cxx_header = "#{model.fetch(:wrapper_header)}"
        PYTHON
      end
    end
  end
end
