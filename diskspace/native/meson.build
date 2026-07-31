project('native', 'c',
  version : '0.1',
  default_options : ['warning_level=3', 'c_std=c11'])

# The flat-arena runtime. No libprotobuf-c, no generated sources.
aerogel_inc = include_directories('../../runtime', 'src')

platform_srcs = []
if host_machine.system() in ['linux', 'darwin']
  platform_srcs += 'src/fs_scan_posix.c'
elif host_machine.system() == 'windows'
  platform_srcs += 'src/fs_scan_windows.c'
endif

if host_machine.system() == 'linux'
  platform_srcs += 'src/os_hooks_linux.c'
elif host_machine.system() == 'darwin'
  platform_srcs += 'src/os_hooks_macos.c'
elif host_machine.system() == 'windows'
  platform_srcs += 'src/os_hooks_windows.c'
endif

library('native',
  'src/exports.c',
  'src/scan.c',
  'src/os_hooks.c',
  platform_srcs,
  include_directories: aerogel_inc,
  install: true)

executable('native',
  'src/_dbg.c',
  'src/scan.c',
  'src/os_hooks.c',
  platform_srcs,
  include_directories: aerogel_inc,
  install: true)
