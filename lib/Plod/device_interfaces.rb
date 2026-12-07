# frozen_string_literal: true

require_relative 'ir'
require_relative 'types'

module Plod
  module DeviceInterfaces
    TYPES = { serial: :ProteaSerial, irq_line: :ProteaIrqLine, time: :ProteaTime }.freeze
    CPP_TYPES = {
      'ProteaSerial' => 'protea::device::Serial',
      'ProteaIrqLine' => 'protea::device::IrqLine',
      'ProteaTime' => 'protea::device::Time'
    }.freeze
    HEADERS = { serial: 'serial.hh', irq_line: 'irq.hh', time: 'time.hh' }.freeze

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
    COMPONENTS = {
      ProteaSerial: component(:ProteaSerial, [[:rx_ready, BOOL], [:read_byte, BYTE],
                                           [:write_byte, nil, [[:byte, BYTE]]]]),
      ProteaIrqLine: component(:ProteaIrqLine, [[:set_level, nil, [[:asserted, BOOL]]]]),
      ProteaTime: component(:ProteaTime, [[:now, NS], [:arm, nil, [[:timer, timer_type], [:delay, NS]]],
                                        [:cancel, nil, [[:timer, timer_type]]]])
    }.freeze
  end
end
