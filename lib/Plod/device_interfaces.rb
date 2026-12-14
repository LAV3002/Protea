# frozen_string_literal: true

require_relative 'ir'
require_relative 'types'

module Plod
  module DeviceInterfaces
    TYPES = {
      serial: :ProteaSerial, irq_line: :ProteaIrqLine, time: :ProteaTime,
      irq_output: :ProteaIrqLines, cycle_time: :ProteaCycleTime
    }.freeze
    CPP_TYPES = {
      'TranslationRequest' => 'protea::device::TranslationRequest',
      'PhysicalMemory' => 'protea::device::PhysicalMemory',
      'ProteaSerial' => 'protea::device::Serial',
      'ProteaIrqLine' => 'protea::device::IrqLine',
      'ProteaTime' => 'protea::device::Time',
      'ProteaIrqLines' => 'protea::device::IrqLines',
      'ProteaCycleTime' => 'protea::device::CycleTime'
    }.freeze
    HEADERS = {
      translation: 'translation.hh', invalidation: 'translation.hh',
      serial: 'serial.hh', irq_line: 'irq.hh', time: 'time.hh',
      irq_output: 'irq.hh', cycle_time: 'time.hh'
    }.freeze
    TIMER_CLOCKS = %i[time cycle_time].freeze

    def self.receiver_type(interface)
      name = TYPES[interface.interface]
      Types::Ref.new(Types::Named.new(name)) if name
    end

    def self.timer_type = Types::Bits.new(32)

    def self.component(name, signatures)
      methods = signatures.map do |method, result, args|
        IR::MethodDecl.new(name: method, args: args || [], ret_type: result, abstract: true)
      end
      IR::ComponentDecl.new(name: name, fields: [], methods: methods)
    end

    BYTE = Types::Bits.new(8)
    NS = Types::Bits.new(64)
    BOOL = Types::Bool.new
    WORD = Types::Bits.new(64)
    OUTPUT_WORD = Types::Ref.new(WORD)
    HANDLER_ARGS = {
      irq_input: [timer_type, BOOL],
      translation: [Types::Ref.new(Types::Named.new(:TranslationRequest)),
                    Types::Ref.new(Types::Named.new(:PhysicalMemory))],
      invalidation: [WORD, Types::Bits.new(16), BOOL, BOOL]
    }.freeze
    COMPONENTS = {
      TranslationRequest: component(:TranslationRequest, [
        [:address, WORD], [:satp, WORD], [:status, WORD], [:privilege, BYTE],
        [:fetch, BOOL], [:store, BOOL], [:functional, BOOL],
        [:read64, nil, [[:address, WORD]]],
        [:compare_exchange64, nil, [[:address, WORD], [:expected, WORD], [:desired, WORD]]],
        [:hit, nil], [:miss, nil], [:success, nil, [[:address, WORD]]],
        [:page_fault, nil], [:access_fault, nil], [:retry, nil]
      ]),
      PhysicalMemory: component(:PhysicalMemory, [
        [:read64, BOOL, [[:address, WORD], [:value, OUTPUT_WORD]]],
        [:compare_exchange64, BOOL, [[:address, WORD], [:expected, WORD], [:desired, WORD], [:observed, OUTPUT_WORD]]]
      ]),
      ProteaSerial: component(:ProteaSerial, [[:rx_ready, BOOL], [:read_byte, BYTE],
                                           [:write_byte, nil, [[:byte, BYTE]]]]),
      ProteaIrqLine: component(:ProteaIrqLine, [[:set_level, nil, [[:asserted, BOOL]]]]),
      ProteaIrqLines: component(:ProteaIrqLines, [[:set_level, nil, [[:context_id, timer_type], [:asserted, BOOL]]]]),
      ProteaTime: component(:ProteaTime, [[:now, NS], [:arm, nil, [[:timer, timer_type], [:delay, NS]]],
                                        [:cancel, nil, [[:timer, timer_type]]]]),
      ProteaCycleTime: component(:ProteaCycleTime, [[:deadline_after, NS, [[:cycles, NS]]],
                                                  [:arm_at, nil, [[:timer, timer_type], [:deadline, NS]]],
                                                  [:cancel, nil, [[:timer, timer_type]]]])
    }.freeze
  end
end
