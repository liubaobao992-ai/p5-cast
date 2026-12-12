if(NOT CMAKE_HOST_SYSTEM_PROCESSOR MATCHES "^(arm64|aarch64)$")
  message(FATAL_ERROR "P5 Cast's native macOS target currently requires Apple Silicon")
endif()
find_program(VEYRA_SWIFT swift REQUIRED)
set(P5CAST_MAC_SIGN_IDENTITY "-" CACHE STRING "Use - for ad hoc signing or a local signing identity")
set(app "${CMAKE_BINARY_DIR}/P5 Cast.app")
set(scratch "${CMAKE_BINARY_DIR}/swift")
configure_file(Info.plist.in Info.plist @ONLY)
add_custom_target(p5cast_mac ALL
  COMMAND /bin/bash "${CMAKE_CURRENT_SOURCE_DIR}/build-app.sh"
          "${CMAKE_BINARY_DIR}" "${CMAKE_CURRENT_BINARY_DIR}/Info.plist" "${P5CAST_MAC_SIGN_IDENTITY}"
  BYPRODUCTS "${app}/Contents/MacOS/P5Cast"
  WORKING_DIRECTORY "${CMAKE_CURRENT_SOURCE_DIR}"
  USES_TERMINAL VERBATIM)
install(DIRECTORY "${app}" DESTINATION . USE_SOURCE_PERMISSIONS)
if(BUILD_TESTING)
  add_test(NAME p5cast_mac_timing COMMAND "${VEYRA_SWIFT}" test --package-path "${CMAKE_CURRENT_SOURCE_DIR}"
           --scratch-path "${scratch}" -j 2)
  add_test(NAME p5cast_mac_gpu COMMAND "${app}/Contents/MacOS/P5Cast" --self-test --benchmark)
  add_test(NAME p5cast_mac_media COMMAND "${app}/Contents/MacOS/P5Cast" --self-test --media-test)
  add_test(NAME p5cast_mac_signature COMMAND codesign --verify --strict --deep "${app}")
  set_tests_properties(p5cast_mac_timing p5cast_mac_gpu p5cast_mac_media p5cast_mac_signature
                       PROPERTIES TIMEOUT 240 RUN_SERIAL TRUE)
endif()
