// Wasmtime's C API is linked into the compiler only.
#include <wasmtime.h>

#ifdef _WIN32
// Resolve Zig's compiler_rt first, before Rust's bundled compiler builtins.
#pragma comment(lib, "wasmtime.lib")
#ifdef __MINGW32__
// Zig's MinGW runtime already contains the UUID definitions.
#pragma comment(linker, "/nodefaultlib:uuid.lib")
#endif
#endif
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef int32_t (*Step)(void *, uint32_t);
typedef void (*Event)(void *, uint32_t, const uint8_t *, size_t, uint32_t);

typedef struct {
    void *ctx;
    Step step;
    Event event;
    wasmtime_instance_t instance;
    const wasm_name_t *fault;
    uint32_t site;
} Host;

static bool equals(const wasm_name_t *name, const char *s) {
    return name->size == strlen(s) && !memcmp(name->data, s, name->size);
}

static bool prefix(const wasm_name_t *name, const char *s) {
    return name->size >= strlen(s) && !memcmp(name->data, s, strlen(s));
}

static bool matches(const wasm_name_t *name, const uint8_t *filter, size_t len) {
    if (!len) return true;
    for (size_t i = 0; i + len <= name->size; i++)
        if (!memcmp(name->data + i, filter, len)) return true;
    return false;
}

static wasm_trap_t *fail(const char *msg) {
    return wasmtime_trap_new(msg, strlen(msg));
}

// Re-enter the same store so the target shares memory, globals and fuel.
static wasm_trap_t *expect_trap(Host *host, wasmtime_context_t *c,
                                const wasm_name_t *name, const wasmtime_val_t *args, size_t n) {
    wasmtime_extern_t target;
    if (!wasmtime_instance_export_get(c, &host->instance, name->data, name->size, &target))
        return fail("missing trap target");
    if (target.kind != WASMTIME_EXTERN_FUNC) {
        wasmtime_extern_delete(&target);
        return fail("invalid trap target");
    }
    wasm_functype_t *type = wasmtime_func_type(c, &target.of.func);
    size_t count = wasm_functype_results(type)->size;
    wasm_functype_delete(type);
    wasmtime_val_t *results = count ? calloc(count, sizeof(*results)) : NULL;
    if (count && !results) {
        wasmtime_extern_delete(&target);
        return fail("out of memory");
    }
    wasm_trap_t *trap = NULL;
    wasmtime_error_t *err = wasmtime_func_call(c, &target.of.func, args, n, results, count, &trap);
    wasmtime_extern_delete(&target);
    if (!err && !trap)
        for (size_t i = 0; i < count; i++) wasmtime_val_unroot(&results[i]);
    free(results);
    if (err) {
        wasmtime_error_delete(err);
        return fail("trap target call failed");
    }
    if (!trap) return fail("expected trap");
    wasmtime_trap_code_t code;
    if (host->fault || !wasmtime_trap_code(trap, &code) ||
        code < WASMTIME_TRAP_CODE_MEMORY_OUT_OF_BOUNDS ||
        code > WASMTIME_TRAP_CODE_UNREACHABLE_CODE_REACHED) return trap;
    wasm_trap_delete(trap);
    return NULL;
}

static wasm_trap_t *dispatch(void *env, wasmtime_caller_t *caller,
                             const wasmtime_val_t *args, size_t n,
                             wasmtime_val_t *out, size_t count) {
    wasmtime_context_t *c = wasmtime_caller_context(caller);
    Host *host = wasmtime_context_get_data(c);
    const wasm_name_t *name = wasm_importtype_name(env);
    if (host->step) {
        if (n != 1 || count != 1 || args[0].kind != WASMTIME_I32)
            return fail("invalid comptime arguments");
        int32_t value = host->step(host->ctx, args[0].of.i32);
        if (value < 0) return fail("comptime operation failed");
        out->kind = WASMTIME_I32;
        out->of.i32 = value;
        return NULL;
    }
    if (equals(wasm_importtype_module(env), "waz:trap"))
        return expect_trap(host, c, name, args, n);
    host->fault = name;
    host->site = n ? args[0].of.i32 : 0;
    return fail("test failed");
}

static void report_counters(Host *host, wasmtime_context_t *c, const wasm_exporttype_vec_t *exports) {
    for (size_t i = 0; i < exports->size; i++) {
        const wasm_name_t *name = wasm_exporttype_name(exports->data[i]);
        if (!prefix(name, "waz:counter:")) continue;
        wasmtime_extern_t item;
        if (!wasmtime_instance_export_get(c, &host->instance, name->data, name->size, &item)) continue;
        if (item.kind == WASMTIME_EXTERN_GLOBAL) {
            wasmtime_val_t value;
            wasmtime_global_get(c, &item.of.global, &value);
            if (value.kind == WASMTIME_I32)
                host->event(host->ctx, 3, (const uint8_t *)name->data, name->size, value.of.i32);
            wasmtime_val_unroot(&value);
        }
        wasmtime_extern_delete(&item);
    }
}

static bool invoke(wasm_engine_t *engine, wasmtime_instance_pre_t *pre, Host host,
                   const wasm_name_t *name, const wasm_exporttype_vec_t *exports) {
    wasmtime_store_t *store = wasmtime_store_new(engine, &host, NULL);
    wasmtime_context_t *c = wasmtime_store_context(store);
    wasm_trap_t *trap = NULL;
    wasmtime_error_t *err = wasmtime_context_set_fuel(c, host.step ? 200000000 : 10000000000ULL);
    if (!err) err = wasmtime_instance_pre_instantiate(pre, c, &host.instance, &trap);
    if (!err && !trap) {
        wasmtime_extern_t item;
        if (!wasmtime_instance_export_get(c, &host.instance, name->data, name->size, &item)) {
            trap = fail("missing entry point");
        } else {
            if (item.kind == WASMTIME_EXTERN_FUNC)
                err = wasmtime_func_call(c, &item.of.func, NULL, 0, NULL, 0, &trap);
            else trap = fail("invalid entry point");
            wasmtime_extern_delete(&item);
        }
    }
    bool ok = !err && !trap;
    if (host.event) {
        host.event(host.ctx, ok ? 0 : 1, (const uint8_t *)name->data, name->size, 0);
        if (ok) report_counters(&host, c, exports);
        else if (host.fault)
            host.event(host.ctx, 2, (const uint8_t *)host.fault->data, host.fault->size, host.site);
        else {
            wasm_name_t msg;
            if (err) wasmtime_error_message(err, &msg);
            else wasm_trap_message(trap, &msg);
            host.event(host.ctx, 2, (const uint8_t *)msg.data, msg.size, 0);
            wasm_byte_vec_delete(&msg);
        }
    }
    if (trap) wasm_trap_delete(trap);
    if (err) wasmtime_error_delete(err);
    wasmtime_store_delete(store);
    return ok;
}

static const char *run(const uint8_t *bytes, size_t len, Host host,
                       const uint8_t *filter, size_t filter_len) {
    wasm_config_t *config = wasm_config_new();
    wasmtime_config_wasm_multi_memory_set(config, true);
    wasmtime_config_consume_fuel_set(config, true);
    wasmtime_config_cranelift_opt_level_set(config, WASMTIME_OPT_LEVEL_NONE);
    wasmtime_config_parallel_compilation_set(config, host.event != NULL);
    wasm_engine_t *engine = wasm_engine_new_with_config(config);
    if (!engine) return "cannot create engine";
    wasmtime_module_t *module = NULL;
    wasmtime_linker_t *linker = wasmtime_linker_new(engine);
    wasmtime_instance_pre_t *pre = NULL;
    wasm_importtype_vec_t imports = {0};
    const char *failure = NULL;
    wasmtime_error_t *err = wasmtime_module_new(engine, bytes, len, &module);
    if (err) goto done;
    wasmtime_module_imports(module, &imports);
    for (size_t i = 0; i < imports.size; i++) {
        wasm_importtype_t *imp = imports.data[i];
        const wasm_name_t *ns = wasm_importtype_module(imp);
        const wasm_name_t *name = wasm_importtype_name(imp);
        const wasm_functype_t *type = wasm_externtype_as_functype_const(wasm_importtype_type(imp));
        bool allowed = host.step ? equals(ns, "ct") && equals(name, "batch")
                                 : equals(ns, "waz:trap") || equals(ns, "waz:fail") ||
                                   equals(ns, "asan") || equals(ns, "loops");
        if (!type || !allowed) {
            failure = "unsupported import";
            goto done;
        }
        err = wasmtime_linker_define_func(linker, ns->data, ns->size, name->data, name->size,
                                          type, dispatch, imp, NULL);
        if (err) goto done;
    }
    err = wasmtime_linker_instantiate_pre(linker, module, &pre);
    if (err) goto done;
    if (host.step) {
        wasm_name_t entry = {3, "run"};
        if (!invoke(engine, pre, host, &entry, NULL)) failure = "comptime execution failed";
    } else {
        wasm_exporttype_vec_t exports;
        wasmtime_module_exports(module, &exports);
        for (size_t i = 0; i < exports.size; i++) {
            const wasm_name_t *name = wasm_exporttype_name(exports.data[i]);
            if (prefix(name, "waz:test:") && matches(name, filter, filter_len))
                invoke(engine, pre, host, name, &exports);
        }
        wasm_exporttype_vec_delete(&exports);
    }
done:
    if (err) {
        wasm_name_t msg;
        wasmtime_error_message(err, &msg);
        fprintf(stderr, "%.*s\n", (int)msg.size, msg.data);
        wasm_byte_vec_delete(&msg);
        wasmtime_error_delete(err);
        failure = "module compilation or linking failed";
    }
    if (pre) wasmtime_instance_pre_delete(pre);
    wasmtime_linker_delete(linker);
    if (module) wasmtime_module_delete(module);
    if (imports.data) wasm_importtype_vec_delete(&imports);
    wasm_engine_delete(engine);
    return failure;
}

const char *waz_eval(const uint8_t *bytes, size_t len, void *ctx, Step step) {
    return run(bytes, len, (Host){.ctx = ctx, .step = step}, NULL, 0);
}

const char *waz_tests(const uint8_t *bytes, size_t len, const uint8_t *filter,
                      size_t n, void *ctx, Event event) {
    return run(bytes, len, (Host){.ctx = ctx, .event = event}, filter, n);
}
