cmake_minimum_required(VERSION 3.10)
project(image_matcher)

set(CMAKE_CXX_STANDARD 11)

# Add library (Standalone, no OpenCV)
add_library(image_matcher SHARED src/image_matcher.cpp)

# No external links needed for this logic
target_link_libraries(image_matcher)