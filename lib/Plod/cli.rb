# frozen_string_literal: true

require 'optparse'

module Plod
  class Cli
    def self.run(argv)
      new(argv).run
    end

    def initialize(argv)
      @argv = argv
      @targets_dir = File.join(root, 'targets')
      @target_name = nil
      @device_name = nil
      @output = nil
      @format = :yaml
    end

    def run
      command = @argv.shift
      case command
      when 'check' then cmd_check
      when 'ir' then cmd_ir
      when 'build' then cmd_build
      when 'gem5-manifest' then cmd_gem5_manifest
      when 'gem5-generate' then cmd_gem5_generate
      when 'targets' then cmd_targets
      when 'version', '--version', '-v' then puts Plod::VERSION
      when 'help', '--help', '-h', nil then print_help
      else
        warn "plod: unknown command '#{command}'"
        print_help
        1
      end
    rescue Plod::Error => e
      warn "plod: error: #{e.message}"
      1
    end

    private

    def root
      @root ||= begin
        spec = Gem.loaded_specs['dsl']
        if spec
          spec.gem_dir
        else
          File.expand_path('../..', __dir__)
        end
      end
    end

    def print_help
      puts <<~HELP
        plod — Protea Language fOr Devices toolchain

        usage: plod <command> [options] <device.rb>...

        commands:
          check <file.rb>...      parse and type-check device descriptions
          ir <file.rb>...         print the device IR (YAML by default)
          build <file.rb>...      generate C++ headers from device descriptions
          gem5-manifest -o FILE <file.rb>...
                                  discover models and list gem5 build outputs
          gem5-generate -m FILE -o DIR [-d NAME]
                                  generate registration or one model from a manifest
          targets                 list available target descriptors
          version                 print version

        options for ir:
          -o, --output FILE       write IR to FILE instead of stdout
          -j, --json              emit JSON instead of YAML

        options for build:
          -o, --output FILE       write header to FILE instead of stdout
          -t, --target NAME       target descriptor name or path (default: auto by device)
          -d, --device NAME       build only this device when a file declares several
      HELP
    end

    def parse_common(opts)
      opts.on('-t NAME', '--target NAME', 'target descriptor name or path') { |v| @target_name = v }
      opts.on('-d NAME', '--device NAME', 'restrict to one device') { |v| @device_name = v.to_sym }
      opts.on('-o FILE', '--output FILE', 'output file') { |v| @output = v }
    end

    def load_and_check(paths)
      paths.map do |path|
        raise Plod::Error, "no such file: #{path}" unless File.exist?(path)

        fe = Plod::Frontend.load_file(path)
        fe.diag.merge!(Plod::Checker.check(fe.program))
        fe
      end
    end

    def report(diag)
      puts diag unless diag.empty?
      if diag.error?
        warn "plod: #{diag.errors.size} error(s) found"
        return 1
      end
      0
    end

    def cmd_check
      paths = @argv
      raise Plod::Error, 'check: no input files (try: plod check lib/Devices/clint.rb)' if paths.empty?

      status = 0
      load_and_check(paths).each do |fe|
        puts "Checking #{fe.program.path}" if paths.size > 1
        status = 1 if report(fe.diag) == 1
      end
      status
    end

    def cmd_ir
      parse_opts(@argv) do |opts|
        opts.on('-j', '--json', 'emit JSON') { @format = :json }
        parse_common(opts)
      end
      merged = load_program('ir')
      return 1 unless merged

      payload = @format == :json ? JSON.pretty_generate(dump_json(merged.to_h)) : Plod.yaml_dump(merged.to_h)
      write_out(payload)
      0
    end

    def dump_json(obj)
      case obj
      when Hash then obj.to_h { |k, v| [k.to_s, dump_json(v)] }
      when Array then obj.map { |v| dump_json(v) }
      when Symbol then obj.to_s
      else obj
      end
    end

    def cmd_build
      parse_opts(@argv) { |opts| parse_common(opts) }
      merged = load_program('build')
      return 1 unless merged

      devices = merged.devices
      devices = devices.select { |d| d.name == @device_name } if @device_name
      raise Plod::Error, "device '#{@device_name}' not found" if devices.empty?

      if @output && devices.size > 1
        raise Plod::Error, '-o cannot be used with multiple devices; pass --device to select one'
      end

      targets = nil
      devices.each do |device|
        if @target_name.nil? && (device.interfaces || device.timers)
          write_out(Backend::CppModel.generate(merged, device))
        else
          targets ||= registry
          target = pick_target(targets, device)
          write_out(Backend::Cpp.generate(merged, device, target))
        end
      end
      0
    end

    def cmd_gem5_manifest
      parse_opts(@argv) do |opts|
        opts.on('-o FILE', '--output FILE') { |value| @output = value }
        opts.on('-t FILE', '--target FILE') { |value| @target_name = value }
      end
      target = @target_name || File.join(@targets_dir, 'gem5.yaml')
      result = JSON.pretty_generate(Backend::Gem5Manifest.discover(@argv, target)) + "\n"
      if @output
        FileUtils.mkdir_p(File.dirname(@output))
        File.write(@output, result) unless File.file?(@output) && File.read(@output) == result
      else
        puts result
      end
      0
    rescue KeyError, Psych::Exception, SystemCallError => e
      raise Plod::Error, "gem5 manifest: #{e.message}"
    end

    def cmd_gem5_generate
      manifest = nil
      parse_opts(@argv) do |opts|
        opts.on('-m FILE', '--manifest FILE') { |value| manifest = value }
        opts.on('-o DIR', '--output DIR') { |value| @output = value }
        opts.on('-d NAME', '--device NAME') { |value| @device_name = value }
      end
      raise Plod::Error, 'gem5-generate requires --manifest and --output' unless manifest && @output && @argv.empty?

      data = JSON.parse(File.read(manifest), symbolize_names: true)
      Backend::Gem5Manifest.new(data).generate(@output, device: @device_name)
      0
    rescue KeyError, JSON::ParserError, SystemCallError => e
      raise Plod::Error, "gem5 generation: #{e.message}"
    end

    def pick_target(targets, device)
      target = if @target_name
                 if File.exist?(@target_name)
                   Plod::Backend::Target.load(@target_name, device: device.name)
                 else
                   targets[@target_name]
                 end
               else
                 targets.for_device(device.name)
               end

      if @target_name
        raise Plod::Error, "unknown target '#{@target_name}' (see: plod targets)" if target.nil?

        unless target.supports_device?(device.name)
          raise Plod::Error, "target '#{target.name}' does not support device '#{device.name}'"
        end
      elsif target.nil?
        raise Plod::Error, "no target supports device '#{device.name}' (see: plod targets)"
      end

      target
    end

    def cmd_targets
      registry.all.each do |t|
        devices = t.devices.empty? ? '(any device)' : t.devices.join(', ')
        puts format('%<name>-16s base=%<base>s  devices=%<devices>s', name: t.name, base: t.base, devices: devices)
      end
      0
    end

    def registry
      Plod::Backend::Target::Registry.new([@targets_dir])
    end

    def load_program(command)
      raise Plod::Error, "#{command}: no input files" if @argv.empty?

      frontends = load_and_check(@argv)
      frontends.each { |fe| puts fe.diag unless fe.diag.empty? }
      merge_programs(frontends.map(&:program)) unless frontends.any? { |fe| fe.diag.error? }
    end

    def merge_programs(programs)
      return programs.first if programs.one?

      merged = Plod::IR::Program.new(path: nil, devices: [], components: [], objects: {}, functions: {})
      merged.notice = programs.filter_map(&:notice).uniq.join("\n\n")
      merged.notice = nil if merged.notice.empty?
      programs.each do |program|
        merged.devices.concat(program.devices)
        merged.components.concat(program.components)
        merged.objects.merge!(program.objects)
        merged.functions.merge!(program.functions)
      end
      merged
    end

    def write_out(payload)
      if @output
        File.write(@output, payload)
      else
        puts payload
      end
    end

    def parse_opts(argv)
      OptionParser.new do |opts|
        yield opts
        opts.on('-h', '--help', 'show help') do
          print_help
          exit 0
        end
      end.parse!(argv)
    end
  end
end
