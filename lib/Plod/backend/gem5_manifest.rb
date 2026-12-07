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
      ADAPTERS = { 'serial_mmio' => ['SerialMmio', 'protea/gem5/serial_mmio.hh'] }.freeze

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
        %i[python_type model_header wrapper_header].each do |key|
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
        headers += models.map { |model| model.fetch(:adapter_header) }.uniq.sort.map do |header|
          { source: "integrations/gem5/#{header}", destination: header }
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
        adapter_class, adapter_header = ADAPTERS.fetch(adapter) do
          raise Plod::Error, "#{device.loc}: unknown gem5 adapter '#{adapter}'"
        end
        if adapter == 'serial_mmio' && signature != %w[mmio serial irq_line time].tally
          raise Plod::Error, "#{device.loc}: serial_mmio expects one MMIO, Serial, IrqLine and Time interface"
        end
        if device.ctor && !device.ctor.args.empty?
          raise Plod::Error, "#{device.loc}: the gem5 adapter cannot supply Ruby constructor arguments"
        end

        basename = name.gsub(/([A-Z]+)([A-Z][a-z])/, '\\1_\\2').gsub(/([a-z0-9])([A-Z])/, '\\1_\\2').downcase
        python_type = "Protea#{name}"
        model_header = "protea/generated/#{basename}_model.hh"
        wrapper_header = "protea/gem5/#{basename}.hh"
        outputs = [model_header, wrapper_header, "#{python_type}.py"].map do |destination|
          { file: File.basename(destination), destination: destination }
        end
        headers = ports.filter_map { |port| DeviceInterfaces::HEADERS[port.interface] }
                       .map { |header| "protea/device/#{header}" }
        {
          name: name, source: path, python_type: python_type, python_base: rule.fetch('python_base'),
          cxx_class: "gem5::#{python_type}", cxx_base: rule.fetch('cxx_base'),
          adapter_class: adapter_class, adapter_header: adapter_header, model_header: model_header,
          wrapper_header: wrapper_header, outputs: outputs, headers: headers,
          params: resolve_params(rule.fetch('params', {}), ports, device.loc)
        }
      end

      def self.resolve_params(parameters, ports, loc)
        parameters.map do |name, param|
          interface, attribute = param.fetch('from').split('.', 2)
          value = ports.find { |port| port.interface.to_s == interface }&.[](attribute)
          unless IDENTIFIER.match?(name) && IDENTIFIER.match?(param.fetch('type')) && value.is_a?(Integer)
            raise Plod::Error, "#{loc}: invalid gem5 parameter '#{name}' from '#{param['from']}'"
          end

          { name: name, type: param.fetch('type'), value: value, description: param.fetch('description') }
        rescue NameError, TypeError
          raise Plod::Error, "#{loc}: invalid gem5 parameter source '#{param['from']}'"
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
        entries = @models.map do |model|
          name = model.fetch(:python_type)
          "SimObject('#{name}.py', sim_objects=['#{name}'])"
        end
        (["Import('*')", ''] + entries).join("\n") + "\n"
      end

      def write(path, content)
        FileUtils.mkdir_p(File.dirname(path))
        File.write(path, content)
      end
    end
  end
end
