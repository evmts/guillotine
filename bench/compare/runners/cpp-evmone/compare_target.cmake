# Injected into evmone CMake build via -DCMAKE_PROJECT_evmone_INCLUDE=...
add_executable(compare-evmone "${CMAKE_CURRENT_LIST_DIR}/main.cpp")
target_include_directories(compare-evmone PRIVATE "${PROJECT_SOURCE_DIR}/lib")
target_link_libraries(compare-evmone PRIVATE
    evmone
    evmone::state
    evmc::evmc_cpp
    intx::intx
    nlohmann_json::nlohmann_json
)
if(CMAKE_SYSTEM_PROCESSOR MATCHES "x86_64|AMD64")
    target_compile_options(compare-evmone PRIVATE -O3 -march=native)
else()
    target_compile_options(compare-evmone PRIVATE -O3 -mcpu=native)
endif()
set_target_properties(compare-evmone PROPERTIES CXX_STANDARD 20 CXX_STANDARD_REQUIRED ON)
