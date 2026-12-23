# oculus-models-openvino: runs OpenVINO models (the NPU). It links the runtime library only; ovgenai-min.h declares the few
# calls it needs, so no -devel package is required. Without the library it is not built (models laid out for OpenVINO then
# cannot be run, and the service says so).
cc = meson.get_compiler('c')
genai_c = cc.find_library('openvino_genai_c', required: false)
if not genai_c.found()
    # Only the runtime library is installed (libopenvino_genai_c.so.<soname>), with no unversioned link for -l to find
    probe = run_command(
        'sh', '-c',
        'ls /usr/lib64/libopenvino_genai_c.so.* /usr/lib/libopenvino_genai_c.so.* /usr/lib/x86_64-linux-gnu/libopenvino_genai_c.so.* 2>/dev/null | grep -E "\\.so\\.[0-9]+$" | head -n1',
        check: false,
    )
    if probe.returncode() == 0 and probe.stdout().strip() != ''
        genai_c = declare_dependency(link_args: [probe.stdout().strip()])
    endif
endif

if genai_c.found()
    executable(
        'oculus-models-openvino',
        'oculus-models-openvino.vala',
        'ovgenai.vapi',
        dependencies: [
            dependency('glib-2.0'), dependency('gobject-2.0'), dependency('gio-2.0'), dependency('gio-unix-2.0'),
            dependency('json-glib-1.0'), dependency('libsoup-3.0'),
            meson.get_compiler('vala').find_library('posix'),
            genai_c,
        ],
        c_args: ['-I' + meson.current_source_dir()],
        install: true,
    )
else
    warning('OpenVINO GenAI (libopenvino_genai_c) not found: oculus-models-openvino is not built')
endif
