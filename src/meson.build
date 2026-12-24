config = configure_file(
    input: 'Config.vala.in',
    output: 'Config.vala',
    configuration: {'DATADIR': datadir},
)

models_sources = files(
    'Enabled.vala',
    'Prefs.vala',
    'Secrets.vala',
    'Provider.vala',
    'Anthropic.vala',
    'Cloud.vala',
    'Hardware.vala',
    'Catalog.vala',
    'Fit.vala',
    'Tools.vala',
    'Store.vala',
    'Weights.vala',
    'ModelList.vala',
    'Api.vala',
    'Installer.vala',
    'Service.vala',
    'Runner.vala',
    'Proxy.vala',
    'Server.vala',
    'Music.vala',
    'Image.vala',
)

daemon = executable(
    'oculus-modelsd',
    models_sources,
    'Main.vala',
    config,
    dependencies: deps,
    install: true,
    install_dir: libexecdir
)
