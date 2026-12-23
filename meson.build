project(
    'com.oculusdesktop.models',
    'vala', 'c',
    version: '27.0',
    license: 'GPL-3.0-or-later',
    meson_version: '>= 0.61'
)

prefix = get_option('prefix')
libexecdir = prefix / get_option('libexecdir')
datadir = prefix / get_option('datadir')

deps = [
    dependency('glib-2.0', version: '>=2.74'),
    dependency('gobject-2.0'),
    dependency('gio-2.0'),
    dependency('gio-unix-2.0'),
    dependency('json-glib-1.0', version: '>=1.6'),
    dependency('libsoup-3.0', version: '>=3.0'),
    dependency('libsecret-1'),
    meson.get_compiler('vala').find_library('posix'),
]

subdir('data')
subdir('openvino')
subdir('src')
subdir('tests')
