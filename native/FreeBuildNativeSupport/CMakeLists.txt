add_executable(FreeBuildResultPolicyTests tests/ResultPolicyTests.cpp)
target_include_directories(FreeBuildResultPolicyTests PRIVATE include)

add_executable(
    FreeBuildBuildContractTests
    tests/BuildContractTests.cpp
    src/BuildContract.cpp)
target_include_directories(FreeBuildBuildContractTests PRIVATE include)
target_compile_definitions(
    FreeBuildBuildContractTests
    PRIVATE
    WIN32_LEAN_AND_MEAN
    NOMINMAX)
target_link_libraries(FreeBuildBuildContractTests PRIVATE bcrypt)

add_executable(FreeBuildInstallSequenceTests tests/InstallSequenceTests.cpp)
target_include_directories(FreeBuildInstallSequenceTests PRIVATE include)

add_library(
    FreeBuildNative
    SHARED
    src/FreeBuildNative.cpp
    src/BuildContract.cpp)
target_include_directories(FreeBuildNative PRIVATE include)
target_compile_definitions(
    FreeBuildNative
    PRIVATE
    WIN32_LEAN_AND_MEAN
    NOMINMAX)
target_link_libraries(FreeBuildNative PRIVATE safetyhook bcrypt)
target_link_options(FreeBuildNative PRIVATE /Brepro)
set_target_properties(FreeBuildNative PROPERTIES OUTPUT_NAME FreeBuildNative)

enable_testing()
add_test(NAME FreeBuildResultPolicyTests COMMAND FreeBuildResultPolicyTests)
add_test(NAME FreeBuildBuildContractTests COMMAND FreeBuildBuildContractTests)
add_test(NAME FreeBuildInstallSequenceTests COMMAND FreeBuildInstallSequenceTests)
