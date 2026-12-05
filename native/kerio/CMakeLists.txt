cmake_minimum_required(VERSION 3.10)
project(kerio_lan LANGUAGES CXX)

add_library(kerio_lan SHARED kerio_lan.cpp)
target_compile_features(kerio_lan PRIVATE cxx_std_14)
target_link_libraries(kerio_lan PRIVATE android)
