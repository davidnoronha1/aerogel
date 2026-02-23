project('native', 'c',
  version : '0.1',
  default_options : ['warning_level=3'])

library('native',
        'src/api.c',
        'src/app.pb-c.c',
        dependencies: [ dependency('libprotobuf-c'), dependency('gstreamer-1.0') ],
        install : true)

executable('native',
           'src/api.c',
           'src/app.pb-c.c',
           'src/_dbg.c',
           dependencies: [ dependency('libprotobuf-c'), dependency('gstreamer-1.0') ],
           install : true)
