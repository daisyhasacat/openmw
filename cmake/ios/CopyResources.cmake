# A root directory named resources is interpreted as a macOS Resources directory by codesign on
# case-insensitive volumes, causing the other files in a flat iOS bundle to be treated as nested code.
file(GLOB entries LIST_DIRECTORIES TRUE "${SOURCE}/*")
foreach(entry IN LISTS entries)
    get_filename_component(name "${entry}" NAME)
    if(name STREQUAL "resources")
        file(MAKE_DIRECTORY "${DESTINATION}/engine-resources")
        file(COPY "${entry}/" DESTINATION "${DESTINATION}/engine-resources")
    else()
        file(COPY "${entry}" DESTINATION "${DESTINATION}")
    endif()
endforeach()
# Remove the old generated layout when rebuilding an existing bundle.
file(REMOVE_RECURSE "${DESTINATION}/resources")
