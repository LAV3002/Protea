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

add_executable(protea_uart_model_test EXCLUDE_FROM_ALL tests/DeviceTests/uart8250.cc)
target_include_directories(protea_uart_model_test PRIVATE include "${PROTEA_GEM5_GENERATED_DIR}")
target_compile_features(protea_uart_model_test PRIVATE cxx_std_17)
add_dependencies(protea_uart_model_test protea_gem5_generate)
add_custom_target(protea_uart_model_check
  COMMAND $<TARGET_FILE:protea_uart_model_test>
  DEPENDS protea_uart_model_test
  VERBATIM
)
