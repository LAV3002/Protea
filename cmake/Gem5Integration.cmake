function(protea_stage_file source destination)
  get_filename_component(destination_dir "${destination}" DIRECTORY)
  add_custom_command(
    OUTPUT "${destination}"
    COMMAND "${CMAKE_COMMAND}" -E make_directory "${destination_dir}"
    COMMAND "${CMAKE_COMMAND}" -E copy_if_different "${source}" "${destination}"
    DEPENDS "${source}"
    VERBATIM
  )
endfunction()

set(protea_gem5_extras "${CMAKE_BINARY_DIR}/gem5-extras/protea_devices")
file(READ "${PROTEA_GEM5_MANIFEST}" protea_gem5_manifest)
set(staged_relative_paths)
set(staged_files)
foreach(group IN ITEMS generated headers)
  string(JSON count LENGTH "${protea_gem5_manifest}" "${group}")
  if(count EQUAL 0)
    continue()
  endif()
  math(EXPR last "${count} - 1")
  foreach(index RANGE ${last})
    string(JSON entry GET "${protea_gem5_manifest}" "${group}" ${index})
    string(JSON destination GET "${entry}" destination)
    if(group STREQUAL "generated")
      string(JSON file GET "${entry}" file)
      set(source "${PROTEA_GEM5_GENERATED_DIR}/${file}")
    else()
      string(JSON file GET "${entry}" source)
      set(source "${CMAKE_SOURCE_DIR}/${file}")
    endif()
    set(staged "${protea_gem5_extras}/${destination}")
    protea_stage_file("${source}" "${staged}")
    list(APPEND staged_relative_paths "${destination}")
    list(APPEND staged_files "${staged}")
  endforeach()
endforeach()

set(staged_inventory "${CMAKE_BINARY_DIR}/gem5-extras/protea_devices.files")
if(EXISTS "${staged_inventory}")
  file(STRINGS "${staged_inventory}" previous_paths)
  foreach(path IN LISTS previous_paths)
    if(NOT path IN_LIST staged_relative_paths)
      set(staged "${protea_gem5_extras}/${path}")
      cmake_path(IS_PREFIX protea_gem5_extras "${staged}" NORMALIZE inside_extras)
      if(inside_extras AND NOT IS_DIRECTORY "${staged}")
        file(REMOVE "${staged}")
      endif()
    endif()
  endforeach()
endif()
list(JOIN staged_relative_paths "\n" staged_inventory_content)
file(CONFIGURE OUTPUT "${staged_inventory}" CONTENT "${staged_inventory_content}\n" @ONLY)

add_custom_target(protea_gem5_stage DEPENDS ${staged_files})
add_dependencies(protea_gem5_stage protea_gem5_generate)

find_program(PROTEA_SCONS_EXECUTABLE NAMES scons DOC "SCons executable for the gem5 build")
if(NOT PROTEA_SCONS_EXECUTABLE)
  set(PROTEA_SCONS_EXECUTABLE scons)
endif()
set(PROTEA_GEM5_JOBS 2 CACHE STRING "Number of parallel SCons jobs for gem5")
option(PROTEA_GEM5_TEST_SERIAL "Include the in-process serial terminal for bare-metal tests" OFF)
set(protea_gem5_build_extras "${protea_gem5_extras}")
if(PROTEA_GEM5_TEST_SERIAL)
  string(APPEND protea_gem5_build_extras ":${CMAKE_SOURCE_DIR}/tests/DeviceTests/gem5_serial")
endif()
add_custom_target(protea_gem5_riscv
  COMMAND "${PROTEA_SCONS_EXECUTABLE}" -j "${PROTEA_GEM5_JOBS}"
          "EXTRAS=${protea_gem5_build_extras}" build/RISCV/gem5.opt
  WORKING_DIRECTORY "${CMAKE_BINARY_DIR}/_deps/gem5-src"
  USES_TERMINAL
  VERBATIM
)
add_dependencies(protea_gem5_riscv gem5 protea_gem5_stage)
