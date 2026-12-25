test_rules = executable('test-rules', [rules_sources, files('TestRules.vala')], dependencies: deps)
test('rules', test_rules)

# The rest runs against a private session bus and sound server, with fakes for the other services and programs
test_deps = deps + [dependency('gio-unix-2.0')]
fakes = executable('fakes', files('Fakes.vala'), dependencies: test_deps, build_by_default: false)
test_services = executable('test-services',
    [rules_sources, service_sources, files('Support.vala', 'FakeCastDevice.vala', 'TestLink.vala', 'TestService.vala',
                                           'TestEnhance.vala', 'TestMpris.vala', 'TestCast.vala', 'TestServices.vala')],
    dependencies: test_deps, build_by_default: false)
test_schemas = custom_target('test-schemas',
    output: 'gschemas.compiled',
    command: [find_program('glib-compile-schemas'), '--targetdir=@OUTDIR@', meson.project_source_root() / 'data'],
    build_by_default: false)

with_sound = find_program('with-sound.sh')
foreach name : ['link', 'service', 'enhance', 'restart', 'mpris', 'cast', 'screen', 'daemon']
    test(name, with_sound,
        args: [test_services, '-p', '/' + name],
        env: ['GSETTINGS_SCHEMA_DIR=' + meson.current_build_dir(),
              'FAKE_BIN=' + meson.current_source_dir() / 'fake-bin',
              'FAKES=' + fakes.full_path(),
              'DAEMON=' + daemon.full_path()],
        depends: [test_schemas, daemon, fakes],
        # They listen on the same loopback port
        is_parallel: false,
        timeout: 90)
endforeach
