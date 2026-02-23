project('native', 'c',
  version : '0.1',
  default_options : ['warning_level=3'])

library('native',
           'src/api.c',
           'src/app.pb-c.c',
           dependencies: [ dependency('libprotobuf-c') ],
           install : true)
