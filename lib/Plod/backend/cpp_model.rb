# frozen_string_literal: true

require_relative 'cpp'
require_relative '../device_interfaces'

module Plod
  module Backend
    class CppModel < Cpp
      ENTRY_NAMES = %i[mmio_size timer_count read_mmio write_mmio receive_serial fire_timer].freeze

      def self.generate(program, device)
        new(program, device).generate
      end

      def initialize(program, device)
        @interfaces = device.interfaces || []
        @mmio = @interfaces.find { |port| port.interface == :mmio }
        @receivers = @interfaces.filter_map do |port|
          type = DeviceInterfaces.receiver_type(port)
          [port.name, type] if type
        end
        @receivers.sort_by! { |_, type| DeviceInterfaces::TYPES.values.index(type.deref.id) }
        @timers = device.timers || []
        @class_name = "#{device.name}Model"
        headers = %w[<array> <cstddef> <cstdint> <map> <string> <vector>]
        headers.concat(@interfaces.filter_map { |port| DeviceInterfaces::HEADERS[port.interface] }
                                  .uniq.map { |header| "protea/device/#{header}" })
        super(program, device, Target.from_h({
          'name' => 'portable', 'namespace' => 'protea', 'register_backend' => 'portable',
          'includes' => headers, 'env' => DeviceInterfaces::CPP_TYPES
        }))
      end

      def generate
        validate_model
        super
      end

      private

      def validate_model
        if @device.methods.any?(&:abstract) || @device.fields.any? { |f| f.abstract || f.inherited } ||
           @program.objects.any? || @program.functions.any?
          raise Plod::Error, "#{@device.loc}: portable models use declared interfaces for external operations"
        end
        if @device.checkpoint || @device.ports&.any? || @device.bit_unions&.any? || @device.ctor&.base_args
          raise Plod::Error, "#{@device.loc}: model uses declarations unsupported by the portable backend"
        end
        members = @device.fields + @device.methods + @device.registers + @device.consts + @device.enums + @timers
        member_names = members.map(&:name) + @receivers.map(&:first)
        if member_names.intersect?(ENTRY_NAMES)
          raise Plod::Error, "#{@device.loc}: model member conflicts with a generated entry point"
        end

        @device.registers.each do |reg|
          extent = reg.size * (reg.seqn || 1)
          unless @mmio && [1, 2, 4, 8].include?(reg.size) && !reg.layout && !reg.address && !reg.window &&
                 reg.offset + extent <= @mmio.size
            raise Plod::Error, "#{reg.loc}: register '#{reg.name}' requires a supported width and must fit its MMIO window"
          end
        end
      end

      def device_class
        line("class #{@class_name} {")
        indent do
          @receivers.each { |name, type| line("[[maybe_unused]] #{cpp_type(type)} #{name};") }
          @timers.each_with_index { |timer, i| line("static constexpr uint32_t #{timer.name} = #{i};") }
          device_members
          @device.methods.each do |method|
            result = cpp_return_type(method.ret_type)
            emit_definition("#{result} #{method.name}(#{cpp_params(method.args).join(', ')})" \
                            "#{' const' if method.const}", method.body)
          end
          line('')
          line('public:')
          emit_ctor
          emit_mmio if @mmio
          emit_callbacks
        end
        line('};')
      end

      def emit_ctor
        ctor = @device.ctor
        args = @receivers.map { |name, type| "#{cpp_type(type)} plod_#{name}" }
        inits = @receivers.map { |name, _| "#{name}(plod_#{name})" }
        if ctor
          args.concat(cpp_params(ctor.args))
          inits.concat(ctor.inits.map { |entry| "#{entry.field}(#{cpp_args(entry.args)})" })
        end
        signature = "#{@class_name}(#{args.join(', ')})"
        signature += " : #{inits.join(', ')}" unless inits.empty?
        emit_definition(signature, ctor&.body || [])
      end

      def emit_mmio
        line("static constexpr uint64_t mmio_size = #{@mmio.size}ULL;")
        line('bool read_mmio(uint64_t offset, std::size_t width, uint64_t &data) {')
        indent do
          dispatchable(:read).each { |reg| emit_mmio_register(reg, :read) }
          line('return false;')
        end
        line('}')
        line('bool write_mmio(uint64_t offset, std::size_t width, uint64_t data) {')
        indent do
          dispatchable(:write).each { |reg| emit_mmio_register(reg, :write) }
          line('return false;')
        end
        line('}')
      end

      def emit_mmio_register(reg, access)
        index = "(offset - #{reg.offset}ULL) / #{reg.size}" if reg.banked?
        offset_test = if index
                        "offset - #{reg.offset}ULL < #{reg.size * reg.seqn}ULL && " \
                          "(offset - #{reg.offset}ULL) % #{reg.size} == 0"
                      else
                        "offset == #{reg.offset}ULL"
                      end
        condition = "width == #{reg.size} && #{offset_test}"
        condition += " && (#{expr(reg.enable_if)})" if reg.enable_if
        line("if (#{condition}) {")
        indent do
          if access == :read
            line("data = #{reg.name}_read(#{index});")
          else
            args = ["static_cast<#{int_type(reg.size * 8)}>(data)", index].compact.join(', ')
            line("#{reg.name}_write(#{args});")
          end
          line('return true;')
        end
        line('}')
      end

      def emit_callbacks
        serial = @interfaces.find { |port| port.interface == :serial }
        line("void receive_serial() { #{serial.handler}(); }") if serial
        return unless @interfaces.any? { |port| port.interface == :time }

        line("static constexpr uint32_t timer_count = #{@timers.length};")
        line('void fire_timer(uint32_t timer) {')
        indent do
          line('switch (timer) {')
          indent do
            @timers.each { |entry| line("case #{entry.name}: #{entry.handler}(); break;") }
            line('default: break;')
          end
          line('}')
        end
        line('}')
      end
    end
  end
end
