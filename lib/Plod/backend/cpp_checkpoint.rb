# frozen_string_literal: true

module Plod
  module Backend
    class Cpp
      private

      def emit_checkpoint
        if custom_method?(:serialize) || custom_method?(:unserialize)
          raise Plod::Error, 'Checkpoint conflicts with handwritten serialize/unserialize methods'
        end

        @checkpoint_emitting = true
        [true, false].each do |save|
          method = save ? 'serialize(CheckpointOut& cp) const' : 'unserialize(CheckpointIn& cp)'
          line("void #{method} override {")
          indent { emit_checkpoint_entries(@device.checkpoint.entries, save) }
          line('}')
          line('')
        end
      ensure
        @checkpoint_emitting = false
      end

      def emit_portable_checkpoint
        @checkpoint_emitting = true
        @portable_checkpoint = true
        entries = @device.checkpoint.entries
        [true, false].each do |save|
          method = save ? 'save_state(Archive& cp) const' : 'load_state(Archive& cp)'
          line("template <class Archive> void #{method} {")
          indent { emit_checkpoint_entries(entries, save) }
          line('}')
        end
        line('void resume_state() {')
        indent do
          entries.select { |entry| entry.kind == :checkpointhook }.each { |entry| line("this->#{entry.name}();") }
        end
        line('}')
      ensure
        @checkpoint_emitting = false
        @portable_checkpoint = false
      end

      def checkpoint_io(function, save, key, value)
        if @portable_checkpoint
          operation = function == 'arrayParam' ? 'array' : 'scalar'
          line("cp.#{operation}(#{key}, #{value});")
        else
          line("#{function}#{save ? 'Out' : 'In'}(cp, #{key}, #{value});")
        end
      end

      def emit_checkpoint_entries(entries, save)
        entries.each do |entry|
          case entry.kind
          when :checkpointvalue
            function = entry.encoding == :array ? 'arrayParam' : 'param'
            if bank_backend? && entry.encoding == :array && entry.destination.kind == :var &&
               @device.registers.any? { |reg| reg.name == entry.destination.name && reg.banked? }
              raise Plod::Error, 'checkpoint native bank arrays require Repeat with scalar entries'
            end

            checkpoint_io(function, save, expr(entry.key), expr(entry.destination))
          when :checkpointrepeat
            line("for (int #{entry.iter} = 0; #{entry.iter} < #{expr(entry.count)}; ++#{entry.iter}) {")
            indent { emit_checkpoint_entries(entry.entries, save) }
            line('}')
          when :checkpointmap
            emit_checkpoint_map(entry, save)
          when :checkpointdelegate
            raise Plod::Error, 'checkpoint Delegate requires a native backend' if @portable_checkpoint

            method = save ? 'serialize' : 'unserialize'
            line("#{expr(entry.destination)}.#{method}(#{expr(entry.prefix)}, cp);")
          when :checkpointinherit
            raise Plod::Error, 'checkpoint Inherit requires a native backend' if @portable_checkpoint

            line("#{@target.base}::#{save ? 'serialize' : 'unserialize'}(cp);")
          when :checkpointhook
            line("this->#{entry.name}();") unless save || @portable_checkpoint
          else
            raise Plod::Error, "unsupported checkpoint entry #{entry.kind}"
          end
        end
      end

      def emit_checkpoint_map(entry, save)
        type = IR.node_type(entry.destination)
        destination = expr(entry.destination)
        index_type = @portable_checkpoint ? 'uint64_t' : 'int'
        line('{')
        indent do
          if save
            line("#{index_type} #{entry.iter} = 0;")
            line("for (const auto& _plod_entry : #{destination}) {")
            indent do
              line("const auto& #{entry.key_name} = _plod_entry.first;")
              line("const auto& #{entry.value_name} = _plod_entry.second;")
              emit_checkpoint_entries(entry.entries, true)
              line("++#{entry.iter};")
            end
            line('}')
            checkpoint_io('param', true, expr(entry.key),
                          "static_cast<#{cpp_type(entry.count_type)}>(#{destination}.size())")
          else
            line("#{cpp_type(entry.count_type)} _plod_count;")
            checkpoint_io('param', false, expr(entry.key), '_plod_count')
            line("#{destination}.clear();") if @portable_checkpoint
            line("for (#{index_type} #{entry.iter} = 0; #{entry.iter} < _plod_count; ++#{entry.iter}) {")
            indent do
              line("#{cpp_type(type.key)} #{entry.key_name}{};")
              line("#{cpp_type(type.elem)} #{entry.value_name}{};")
              emit_checkpoint_entries(entry.entries, false)
              line("#{destination}.insert_or_assign(#{entry.key_name}, #{entry.value_name});")
            end
            line('}')
          end
        end
        line('}')
      end
    end
  end
end
