cmake_minimum_required(VERSION 3.22 FATAL_ERROR)

project(protea)


if(CMAKE_INSTALL_PREFIX_INITIALIZED_TO_DEFAULT)
  set_property(CACHE CMAKE_INSTALL_PREFIX
               PROPERTY VALUE "${CMAKE_BINARY_DIR}/install")
endif()

find_package(Ruby REQUIRED)

include(cmake/Bundler.cmake)
include(cmake/CompilerOptions.cmake)
include(cmake/CPM.cmake)
include(cmake/dependencies.cmake)
include(cmake/Gem5.cmake)

add_subdirectory(lib)
add_subdirectory(sim_lib)
add_subdirectory(sim_gen)
add_subdirectory(dev_gen)
include(cmake/Gem5Integration.cmake)

function(protea_model_check device source)
  set(test "protea_${device}_model_test")
  add_executable("${test}" EXCLUDE_FROM_ALL "tests/DeviceTests/${source}")
  target_include_directories("${test}" PRIVATE include "${PROTEA_GEM5_GENERATED_DIR}")
  target_compile_features("${test}" PRIVATE cxx_std_17)
  add_dependencies("${test}" protea_gem5_generate)
  add_custom_target("protea_${device}_model_check"
    COMMAND $<TARGET_FILE:${test}>
    DEPENDS "${test}"
    VERBATIM
  )
endfunction()

protea_model_check(uart uart8250.cc)
protea_model_check(plic plic.cc)
protea_model_check(mmu mmu.cc)
