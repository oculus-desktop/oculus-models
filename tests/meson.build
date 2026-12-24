fit_test = executable(
    'fit-test',
    models_sources,
    'FitTest.vala',
    dependencies: deps,
)
test('fit', fit_test, env: {'CATALOG': meson.project_source_root() / 'data' / 'catalog.json'})

dbus_run_session = find_program('dbus-run-session', required: false)
if dbus_run_session.found()
    test(
        'install',
        dbus_run_session,
        args: ['--', find_program('bash'), files('install-test.sh'), daemon, meson.current_source_dir()],
        timeout: 60,
    )
endif

if dbus_run_session.found()
    test(
        'progress',
        dbus_run_session,
        args: ['--', find_program('bash'), files('progress-test.sh'), daemon, meson.current_source_dir()],
        timeout: 90,
    )
endif

if dbus_run_session.found()
    test(
        'run',
        dbus_run_session,
        args: ['--', find_program('bash'), files('run-test.sh'), daemon, meson.current_source_dir()],
        timeout: 90,
    )
    test(
        'resident',
        dbus_run_session,
        args: ['--', find_program('bash'), files('resident-test.sh'), daemon, meson.current_source_dir()],
        timeout: 60,
    )
endif

if dbus_run_session.found()
    test(
        'image',
        dbus_run_session,
        args: ['--', find_program('bash'), files('image-test.sh'), daemon, meson.current_source_dir()],
        timeout: 90,
    )
endif

if dbus_run_session.found()
    test(
        'disabled',
        dbus_run_session,
        args: ['--', find_program('bash'), files('disabled-test.sh'), daemon, meson.current_source_dir()],
        timeout: 60,
    )
endif

# Downloads a real model from ghcr: only when OCULUS_TEST_MIRROR=<model id> is set (exit 77 skips it otherwise)
if dbus_run_session.found()
    test(
        'mirror',
        dbus_run_session,
        args: ['--', find_program('bash'), files('mirror-test.sh'), daemon, meson.current_source_dir()],
        timeout: 3600,
        is_parallel: false,
    )
endif

test(
    'prefs',
    find_program('bash'),
    args: [files('prefs-test.sh'), daemon, meson.current_source_dir()],
    timeout: 60,
)

if dbus_run_session.found()
    test(
        'cloud',
        dbus_run_session,
        args: ['--', find_program('python3'), files('cloud-test.py'), daemon, meson.current_source_dir()],
        timeout: 120,
    )
endif

translate_test = executable(
    'translate-test',
    files(meson.project_source_root() / 'src' / 'Provider.vala', meson.project_source_root() / 'src' / 'Anthropic.vala', 'TranslateTest.vala'),
    dependencies: deps,
)
test('translate', translate_test, args: [meson.current_source_dir() / 'golden'])
