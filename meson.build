project(
    'com.oculusdesktop.audionetwork',
    'vala', 'c',
    version: '27.0',
    meson_version: '>= 0.61'
)

gnome = import('gnome')

prefix = get_option('prefix')
bindir = prefix / get_option('bindir')
datadir = prefix / get_option('datadir')

add_project_arguments('-DG_LOG_DOMAIN="oculus-audio-network"', language: 'c')
add_project_arguments('--vapidir', meson.current_source_dir() / 'vapi', language: 'vala')

deps = [
    dependency('glib-2.0', version: '>=2.74'),
    dependency('gio-2.0'),
    dependency('gobject-2.0'),
    dependency('json-glib-1.0', version: '>=1.6'),
    dependency('libsoup-3.0'),
    dependency('libpulse'),
    dependency('libpulse-mainloop-glib'),
    meson.get_compiler('vala').find_library('posix'),
]

subdir('data')
subdir('src')
subdir('tests')
