# frozen_string_literal: true

require_relative 'cpp'
require_relative '../device_interfaces'

module Plod
  module Backend
    class CppModel < Cpp
      ENTRY_NAMES = %i[mmio_size timer_count read_mmio write_mmio receive_serial fire_timer set_source_level
                       translate Walk beginWalk resumeWalk invalidate save_state load_state resume_state].freeze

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
        @layouts = device.registers.select(&:layout)
        headers = %w[<array> <cstddef> <cstdint> <map> <stdexcept> <string> <vector>]
        headers << 'protea/device/mmio_layout.hh' unless @layouts.empty?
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
        if @device.ports&.any? || @device.bit_unions&.any? || @device.ctor&.base_args
          raise Plod::Error, "#{@device.loc}: model uses declarations unsupported by the portable backend"
        end
        members = @device.fields + @device.methods + @device.registers + @device.consts + @device.enums + @timers
        member_names = members.map(&:name) + @receivers.map(&:first)
        if member_names.intersect?(ENTRY_NAMES) || member_names.any? { |name| name.to_s.start_with?('_plod_') }
          raise Plod::Error, "#{@device.loc}: model member conflicts with a generated entry point"
        end

        @device.registers.each do |reg|
          extent = reg.size * (reg.seqn || 1)
          window = reg.window || @mmio&.size.to_i - reg.offset
          unless @mmio && [1, 2, 4, 8].include?(reg.size) && !reg.address &&
                 (!@mmio.access_width || reg.size == @mmio.access_width) &&
                 reg.offset + window <= @mmio.size && extent <= window &&
                 (!(reg.layout || @mmio.access_width) || reg.offset % reg.size == 0)
            raise Plod::Error, "#{reg.loc}: register '#{reg.name}' requires a supported width and must fit its MMIO window"
          end
          reg.layout&.flatten&.each { |node| layout_expr(node, reg) }
        end
      end

      def device_class
        @interfaces.each { |port| emit_type_structs(Types::Named.new(port.walk_state)) if port.walk_state }
        line("class #{@class_name} {")
        indent do
          @receivers.each { |name, type| line("[[maybe_unused]] #{cpp_type(type)} #{name};") }
          @timers.each_with_index { |timer, i| line("static constexpr uint32_t #{timer.name} = #{i};") }
          @layouts.each { |reg| line("device::MmioLayout<#{reg.layout.size}> _plod_#{reg.name};") }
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
          emit_portable_checkpoint if @device.checkpoint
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
        line("#{signature} {")
        indent do
          ctor&.validation&.each { |node| stmt(node) }
          emit_layout_init unless @layouts.empty?
          ctor&.body&.each { |node| stmt(node) }
        end
        line('}')
      end

      def stmt(node)
        return super unless node.kind == :require

        message = "#{@device.name}: #{node.message}".dump
        line("if (!(#{expr(node.cond)})) throw std::invalid_argument(#{message});")
      end

      def cast_expr(node)
        if node.type.is_a?(Types::Str) && IR.node_type(node.value)&.numeric?
          return "std::to_string(#{expr(node.value)})"
        end

        super
      end

      def layout_expr(node, reg)
        label = "#{@device.name}.#{reg.name}".dump
        case node.kind
        when :const
          return "device::layout_value(#{expr(node)}, #{label})" if node.value.is_a?(Integer) &&
                                                                    node.value.between?(0, (1 << 64) - 1)
        when :var
          constant = @device.consts.find { |entry| entry.name == node.name }
          config = @device.fields.find { |entry| entry.name == node.name && entry.config }
          return "device::layout_value(this->#{node.name}, #{label})" if constant || config
        when :binop
          if %i[add sub mul div rem].include?(node.op)
            return "device::layout_arithmetic('#{BINOPS.fetch(node.op)}', #{layout_expr(node.lhs, reg)}, " \
                   "#{layout_expr(node.rhs, reg)}, #{label})"
          end
        end
        raise Plod::Error, "#{reg.loc}: Layout for #{@device.name}.#{reg.name} requires constant or Config arithmetic"
      end

      def emit_layout_init
        @device.registers.each do |reg|
          name = "_plod_#{reg.name}"
          window = reg.window || @mmio.size - reg.offset
          dimensions = if reg.layout
                         reg.layout.map { |count, step| "{#{layout_expr(count, reg)}, #{layout_expr(step, reg)}}" }
                       else
                         line("device::MmioLayout<1> #{name};")
                         ["{#{reg.seqn || 1}ULL, #{reg.size}ULL}"]
                       end
          label = "#{@device.name}.#{reg.name}".dump
          line("#{name}.configure(#{label}, #{reg.offset}ULL, #{reg.size}ULL, #{window}ULL, " \
               "{{#{dimensions.join(', ')}}});")
        end
        @device.registers.combination(2) do |a, b|
          next unless a.layout || b.layout
          next if [a.access, b.access].sort == %i[ro wo]

          line("_plod_#{a.name}.check_disjoint(_plod_#{b.name});")
        end
        @layouts.each do |reg|
          label = "#{@device.name}.#{reg.name}".dump
          line("if (_plod_#{reg.name}.size() > #{reg.name}.max_size()) " \
               "device::invalid_layout(#{label}, \"register storage is too large\");")
        end
        @layouts.each { |reg| line("#{reg.name}.resize(_plod_#{reg.name}.size());") }
      end

      def emit_mmio
        line("static constexpr uint64_t mmio_size = #{@mmio.size}ULL;")
        line('bool read_mmio(uint64_t offset, std::size_t width, uint64_t &data) {')
        indent do
          emit_mmio_access(:read)
        end
        line('}')
        line('bool write_mmio(uint64_t offset, std::size_t width, uint64_t data) {')
        indent do
          emit_mmio_access(:write)
        end
        line('}')
      end

      def emit_mmio_access(access)
        line('if (offset >= mmio_size || width == 0 || width > mmio_size - offset) return false;')
        if @mmio.access_width
          line("if (width != #{@mmio.access_width} || offset % width != 0) return false;")
        end
        line('uint64_t _plod_index;') if dispatchable(access).any?(&:layout)
        dispatchable(access).each { |reg| emit_mmio_register(reg, access) }
        if @mmio.reserved == :raz_wi
          line('data = 0;') if access == :read
          line('return true;')
        else
          line('return false;')
        end
      end

      def emit_mmio_register(reg, access)
        offset_test = if reg.layout
                        index = '_plod_index'
                        "_plod_#{reg.name}.decode(offset, #{index})"
                      elsif reg.seqn
                        index = "(offset - #{reg.offset}ULL) / #{reg.size}"
                        "offset - #{reg.offset}ULL < #{reg.size * reg.seqn}ULL && " \
                          "(offset - #{reg.offset}ULL) % #{reg.size} == 0"
                      else
                        "offset == #{reg.offset}ULL"
                      end
        condition = "width == #{reg.size} && #{offset_test}"
        @register = reg
        condition += " && (#{expr(reg.enable_if)})" if reg.enable_if && !reg.banked?
        line("if (#{condition}) {")
        indent do
          if reg.banked? && reg.enable_if
            line("if ([[maybe_unused]] const uint64_t cid = #{index}; #{expr(reg.enable_if)}) {")
            indent { emit_register_access(reg, access, 'cid') }
            line('}')
          else
            emit_register_access(reg, access, index)
          end
        end
        line('}')
      end

      def emit_register_access(reg, access, index)
        if access == :read
          line("data = #{reg.name}_read(#{index});")
        else
          args = ["static_cast<#{int_type(reg.size * 8)}>(data)", index].compact.join(', ')
          line("#{reg.name}_write(#{args});")
        end
        line('return true;')
      end

      def emit_walk(port)
        line("using Walk = device::TranslationWalk<#{port.walk_state}>;")
        line('void beginWalk(Walk &walk) {')
        indent do
          line('walk.request.reset();')
          line('walk.state = {};')
          line("this->#{port.handler}(walk.request, walk.state);")
        end
        line('}')
        line('void resumeWalk(Walk &walk, bool ok, uint64_t value) {')
        indent do
          line('auto &request = walk.request;')
          line('auto operation = request.operation().operation;')
          line('request.consume();')
          line('if (!ok) { request.access_fault(); return; }')
          line('if (operation == device::MemoryOperation::Read64)')
          indent { line("this->#{port.on_read}(request, walk.state, value);") }
          line('else')
          indent { line("this->#{port.on_exchange}(request, walk.state, value);") }
          line('if (request.retrying()) beginWalk(walk);')
        end
        line('}')
        line('device::TranslationResult translate(const device::TranslationContext &context, device::PhysicalMemory &memory) {')
        indent { line('return device::runTranslation(*this, context, memory);') }
        line('}')
      end

      def emit_callbacks
        request = @interfaces.find { |port| port.interface == :translation }
        if request&.walk_state
          emit_walk(request)
        elsif request
          line('device::TranslationResult translate(const device::TranslationContext &context, device::PhysicalMemory &memory) {')
          indent do
            line('for (;;) {')
            indent do
              line('device::TranslationRequest request(context);')
              line("this->#{request.handler}(request, memory);")
              line('if (!request.retrying()) return request.outcome();')
            end
            line('}')
          end
          line('}')
        end
        fence = @interfaces.find { |port| port.interface == :invalidation }
        if fence
          line('void invalidate(uint64_t address, uint16_t asid, bool all_addresses, bool all_asids) {')
          indent { line("this->#{fence.handler}(address, asid, all_addresses, all_asids);") }
          line('}')
        end
        serial = @interfaces.find { |port| port.interface == :serial }
        line("void receive_serial() { #{serial.handler}(); }") if serial
        irq = @interfaces.find { |port| port.interface == :irq_input }
        if irq
          line("void set_source_level(uint32_t source_id, bool asserted) { #{irq.handler}(source_id, asserted); }")
        end
        return unless @interfaces.any? { |port| DeviceInterfaces::TIMER_CLOCKS.include?(port.interface) }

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
