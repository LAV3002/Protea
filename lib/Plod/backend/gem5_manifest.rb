# frozen_string_literal: true

require 'fileutils'
require 'json'
require_relative 'cpp_model'
require_relative 'gem5_wrapper'
require_relative 'gem5_simobject'
require_relative '../frontend'
require_relative '../sema'

module Plod
  module Backend
    class Gem5Manifest
      IDENTIFIER = /\A[A-Za-z][A-Za-z0-9_]*\z/
      ADAPTERS = {
        'riscv_tlb' => { class: 'RiscvTlb', interfaces: %w[translation invalidation], mmu: true },
        'serial_mmio' => { class: 'SerialMmio', interfaces: %w[mmio serial irq_line time] },
        'plic_mmio' => { class: 'PlicMmio', interfaces: %w[mmio irq_input irq_output cycle_time],
                         python: 'protea_plic.py' }
      }.freeze

      def self.discover(paths, target_path)
        target = Plod.yaml_load_file(target_path)
        bindings = target['bindings'] if target.is_a?(Hash)
        unless bindings.is_a?(Hash) && bindings.values.all? { |rule| rule.is_a?(Hash) && rule['interfaces'].is_a?(Array) }
          raise Plod::Error, "#{target_path}: gem5 bindings must map names to rules with an interface list"
        end

        files = paths.map { |path| File.expand_path(path) }.uniq.sort
        models = files.flat_map do |path|
          program = load_program(path)
          program.devices.map { |device| model_description(device, path, bindings) }
        end.sort_by { |model| model.fetch(:name) }
        exported = models.flat_map do |model|
          model.values_at(:python_type, :mmu_type).compact.map { |name| [name, model[:source]] }
        end
        exported.group_by(&:first).each do |name, entries|
          next if entries.one?

          raise Plod::Error, "gem5 output '#{name}' is shared by #{entries.map(&:last).join(', ')}"
        end
        %i[model_header wrapper_header].each do |key|
          collision = models.group_by { |model| model.fetch(key) }.find { |_, entries| entries.size > 1 }
          next unless collision

          output, entries = collision
          raise Plod::Error, "gem5 output '#{output}' is shared by #{entries.map { |entry| entry[:source] }.join(', ')}"
        end

        generated = models.flat_map { |model| model.fetch(:outputs) }
        generated << { file: 'SConscript', destination: 'SConscript' }
        headers = models.flat_map { |model| model.fetch(:headers) }.uniq.sort.map do |header|
          { source: "include/#{header}", destination: header }
        end
        headers += models.flat_map { |model| model.values_at(:adapter_header, :python_helper).compact }
                         .uniq.sort.map do |file|
          { source: "integrations/gem5/#{file}", destination: file }
        end
        if models.any? { |model| model[:mmu_type] }
          %w[ProteaRiscvWalker.py protea/gem5/riscv_walker.hh].each do |file|
            headers << { source: "integrations/gem5/#{file}", destination: file }
          end
        end
        { models: models, generated: generated, headers: headers }
      end

      def self.model_description(device, path, bindings)
        name = device.name.to_s
        raise Plod::Error, "#{device.loc}: invalid gem5 model identifier '#{name}'" unless IDENTIFIER.match?(name)

        ports = device.interfaces || []
        signature = ports.map { |port| port.interface.to_s }.tally
        matches = bindings.select { |_, rule| rule.fetch('interfaces').tally == signature }
        unless matches.one?
          declared = ports.map(&:interface).join(', ')
          matched = matches.empty? ? 'none' : matches.keys.join(', ')
          raise Plod::Error, "#{device.loc}: #{name} declares [#{declared}]; expected one gem5 binding, found #{matched}"
        end

        rule = matches.values.first
        adapter = rule.fetch('adapter')
        binding = ADAPTERS.fetch(adapter) do
          raise Plod::Error, "#{device.loc}: unknown gem5 adapter '#{adapter}'"
        end
        unless signature == binding.fetch(:interfaces).tally
          raise Plod::Error, "#{device.loc}: #{adapter} expects #{binding.fetch(:interfaces).join(', ')}"
        end
        if binding[:mmu] && !ports.find { |port| port.interface == :translation }.walk_state
          raise Plod::Error, "#{device.loc}: riscv_tlb requires a resumable Translation with State"
        end
        expected = rule.fetch('constructor', {}).to_a
        args = (device.ctor&.args || []).map { |arg, type| [arg.to_s, type.name.upcase] }
        unless args == expected
          raise Plod::Error, "#{device.loc}: #{adapter} constructor expects #{expected.map { |pair| pair.join(': ') }.join(', ')}"
        end

        basename = name.gsub(/([A-Z]+)([A-Z][a-z])/, '\\1_\\2').gsub(/([a-z0-9])([A-Z])/, '\\1_\\2').downcase
        python_type = "Protea#{name}"
        mmu_type = python_type if binding[:mmu]
        python_type += 'TLB' if mmu_type
        model_header = "protea/generated/#{basename}_model.hh"
        wrapper_header = "protea/gem5/#{basename}.hh"
        outputs = [model_header, wrapper_header, "#{python_type}.py"].map do |destination|
          { file: File.basename(destination), destination: destination }
        end
        headers = ports.filter_map { |port| DeviceInterfaces::HEADERS[port.interface] }.uniq
                       .map { |header| "protea/device/#{header}" }
        headers << 'protea/device/mmio_layout.hh' if device.registers.any?(&:layout)
        {
          name: name, source: path, python_type: python_type, mmu_type: mmu_type, python_base: rule.fetch('python_base'),
          cxx_class: "gem5::#{python_type}", cxx_base: rule.fetch('cxx_base'),
          adapter_class: binding.fetch(:class), adapter_header: "protea/gem5/#{adapter}.hh",
          python_helper: binding[:python], model_header: model_header,
          wrapper_header: wrapper_header, outputs: outputs, headers: headers,
          params: resolve_params(rule.fetch('params', {}), ports, device.loc)
        }
      end

      def self.resolve_params(parameters, ports, loc)
        parameters.map do |name, param|
          type = param.fetch('type')
          origin = param['from']
          value = param['default']
          if origin
            interface, attribute = origin.split('.', 2)
            port = ports.find { |entry| entry.interface.to_s == interface }
            value = port[attribute] if port && attribute && port.members.include?(attribute.to_sym)
          end
          if !IDENTIFIER.match?(name) || !IDENTIFIER.match?(type) ||
             (origin && (param.key?('default') || value.nil?)) ||
             (param['inherited'] && value.nil?) ||
             (!value.nil? && !(type == 'String' ? value.is_a?(String) : value.is_a?(Integer)))
            raise Plod::Error, "#{loc}: invalid gem5 parameter '#{name}'"
          end

          { name: name, type: type, value: value, description: param.fetch('description'),
            inherited: param['inherited'] }
        end
      end

      def self.load_program(path)
        frontend = Plod::Frontend.load_file(path, interfaces_only: true)
        if !frontend.diag.error? && !frontend.program.devices.empty?
          frontend.diag.merge!(Plod::Checker.check(frontend.program))
        end
        raise Plod::Error, frontend.diag.to_s if frontend.diag.error?

        warn frontend.diag unless frontend.diag.empty?
        frontend.program
      end

      def initialize(manifest)
        @models = manifest.fetch(:models)
      end

      def generate(directory, device: nil)
        unless device
          write(File.join(directory, 'SConscript'), scons_registration)
          return
        end

        model = @models.find { |entry| entry[:name] == device }
        raise Plod::Error, "device '#{device}' is missing from the gem5 manifest" unless model

        program = self.class.load_program(model.fetch(:source))
        declaration = program.devices.find { |entry| entry.name.to_s == device }
        raise Plod::Error, "device '#{device}' was removed; refresh the gem5 manifest" unless declaration

        contents = [CppModel.generate(program, declaration), Gem5Wrapper.generate(model), Gem5Simobject.generate(model)]
        model.fetch(:outputs).zip(contents).each do |output, content|
          write(File.join(directory, output.fetch(:file)), content)
        end
      end

      def scons_registration
        helpers = @models.filter_map { |model| model[:python_helper] }.uniq.map do |file|
          "PySource('m5.objects', '#{file}')"
        end
        if @models.any? { |model| model[:mmu_type] }
          helpers << "SimObject('ProteaRiscvWalker.py', sim_objects=['ProteaRiscvWalker'])"
        end
        entries = @models.map do |model|
          name = model.fetch(:python_type)
          "SimObject('#{name}.py', sim_objects=['#{name}'])"
        end
        (["Import('*')", ''] + helpers + entries).join("\n") + "\n"
      end

      def write(path, content)
        FileUtils.mkdir_p(File.dirname(path))
        File.write(path, content)
      end
    end
  end
end
