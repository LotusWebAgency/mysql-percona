# Loaded after every project() through CMAKE_PROJECT_INCLUDE by server-cmake.sh
# for PGO builds: each LTO link runs -flto=$(nproc), so at most two links run at
# once. MySQL's CMakeLists.txt resets JOB_POOLS after its own project() call;
# the bundled libraries' project() calls come later and add the pool back.
get_property(_pools GLOBAL PROPERTY JOB_POOLS)
if(NOT _pools MATCHES "(^|;)lto=")
  set_property(GLOBAL APPEND PROPERTY JOB_POOLS lto=2)
endif()
