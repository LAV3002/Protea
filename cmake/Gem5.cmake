include(ExternalProject)

# Match the gem5 revision used by Protea's peripheral reference fixtures.
ExternalProject_Add(gem5
  PREFIX "${CMAKE_BINARY_DIR}/_deps/gem5"
  SOURCE_DIR "${CMAKE_BINARY_DIR}/_deps/gem5-src"
  GIT_REPOSITORY https://github.com/gem5/gem5.git
  GIT_TAG f5c5a6e390f55dd5984977815bf9d0bd05da6945
  GIT_PROGRESS TRUE
  CONFIGURE_COMMAND ""
  BUILD_COMMAND ""
  INSTALL_COMMAND ""
  EXCLUDE_FROM_ALL TRUE
)
