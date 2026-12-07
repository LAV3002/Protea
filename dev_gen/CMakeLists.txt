project(protea_devgen)

file(GLOB_RECURSE PROTEA_PLOD_SOURCES CONFIGURE_DEPENDS
  "${CMAKE_SOURCE_DIR}/lib/Plod/*.rb")

set(PROTEA_DEVGEN_DEVICES Clint ns16550 Plic MmioVirtIO
    I8042 I82094AA I8237 I8254 I8259)

foreach(dev ${PROTEA_DEVGEN_DEVICES})
  if(dev STREQUAL "MmioVirtIO")
    set(dev_src vio_mmio)
  else()
    string(TOLOWER "${dev}" dev_src)
  endif()
  add_custom_command(
    OUTPUT ${dev}.hh
    COMMAND ${BUNDLE_PATH} exec ruby ${CMAKE_SOURCE_DIR}/exe/plod build
            ${CMAKE_SOURCE_DIR}/lib/Devices/${dev_src}.rb
            -d ${dev}
            -o ${CMAKE_CURRENT_BINARY_DIR}/${dev}.hh
    DEPENDS ${CMAKE_SOURCE_DIR}/lib/Devices/${dev_src}.rb
            ${CMAKE_SOURCE_DIR}/targets/gem5.yaml
            ${CMAKE_SOURCE_DIR}/lib/Plod.rb
            ${PROTEA_PLOD_SOURCES}
    COMMENT "Generating device header ${dev}.hh (${PROJECT_NAME})"
  )
  add_custom_target(protea_devgen_${dev} DEPENDS ${dev}.hh)
  install(FILES ${CMAKE_CURRENT_BINARY_DIR}/${dev}.hh DESTINATION share/)
endforeach()

add_custom_target(${PROJECT_NAME} ALL
  DEPENDS protea_devgen_Clint protea_devgen_ns16550
          protea_devgen_Plic protea_devgen_MmioVirtIO
          protea_devgen_I8042 protea_devgen_I82094AA protea_devgen_I8237
          protea_devgen_I8254 protea_devgen_I8259)

file(GLOB protea_device_sources CONFIGURE_DEPENDS "${CMAKE_SOURCE_DIR}/lib/Devices/*.rb")
set(plod_dependencies "${CMAKE_SOURCE_DIR}/exe/plod" "${CMAKE_SOURCE_DIR}/lib/Plod.rb"
  "${CMAKE_SOURCE_DIR}/targets/gem5.yaml" ${PROTEA_PLOD_SOURCES})
set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS
  ${protea_device_sources} ${plod_dependencies})

set(generated_dir "${CMAKE_CURRENT_BINARY_DIR}/gem5")
set(manifest_path "${generated_dir}/manifest.json")
set(plod "${Ruby_EXECUTABLE}" "${CMAKE_SOURCE_DIR}/exe/plod")
execute_process(
  COMMAND ${plod} gem5-manifest --output "${manifest_path}" ${protea_device_sources}
  COMMAND_ERROR_IS_FATAL ANY
)
file(READ "${manifest_path}" manifest)

set(generated_files "${generated_dir}/SConscript")
add_custom_command(
  OUTPUT "${generated_dir}/SConscript"
  COMMAND ${plod} gem5-generate --manifest "${manifest_path}" --output "${generated_dir}"
  DEPENDS "${manifest_path}" ${plod_dependencies}
  VERBATIM
)

string(JSON model_count LENGTH "${manifest}" models)
if(model_count GREATER 0)
  math(EXPR last_model "${model_count} - 1")
  foreach(index RANGE ${last_model})
    string(JSON model GET "${manifest}" models ${index})
    string(JSON name GET "${model}" name)
    string(JSON source GET "${model}" source)
    string(JSON output_count LENGTH "${model}" outputs)
    math(EXPR last_output "${output_count} - 1")
    set(outputs)
    foreach(output_index RANGE ${last_output})
      string(JSON file GET "${model}" outputs ${output_index} file)
      list(APPEND outputs "${generated_dir}/${file}")
    endforeach()
    add_custom_command(
      OUTPUT ${outputs}
      COMMAND ${plod} gem5-generate --manifest "${manifest_path}" --device "${name}"
              --output "${generated_dir}"
      DEPENDS "${source}" "${manifest_path}" ${plod_dependencies}
      COMMENT "Generating Protea model and gem5 bindings for ${name}"
      VERBATIM
    )
    list(APPEND generated_files ${outputs})
  endforeach()
endif()

add_custom_target(protea_gem5_generate DEPENDS ${generated_files})
set(PROTEA_GEM5_GENERATED_DIR "${generated_dir}" PARENT_SCOPE)
set(PROTEA_GEM5_MANIFEST "${manifest_path}" PARENT_SCOPE)
