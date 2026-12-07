# frozen_string_literal: true

module Plod
  module Backend
    module Gem5Wrapper
      def self.generate(model)
        name = model.fetch(:python_type)
        template = "::protea::gem5_adapter::#{model.fetch(:adapter_class)}<" \
                   "#{model.fetch(:cxx_base)}, ::protea::#{model.fetch(:name)}Model, #{name}Params>"
        <<~CPP
          #pragma once

          #include "params/#{name}.hh"
          #include "#{model.fetch(:adapter_header)}"
          #include "#{model.fetch(:model_header)}"

          namespace gem5
          {

          class #{name} : public #{template}
          {
              using Adapter = #{template};

            public:
              using Params = #{name}Params;
              explicit #{name}(const Params &params) : Adapter(params) {}
          };

          } // namespace gem5
        CPP
      end
    end
  end
end
