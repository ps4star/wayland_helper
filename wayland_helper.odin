package wayland_helper

import "core:os"
import "core:fmt"
import "core:log"
import "core:sys/linux"
import "core:strings"
import wl "./wayland"
import xdg "./wayland/xdg"

Error_Code :: enum {
  OK = 0,
  Could_Not_Connect,
  Could_Not_Obtain_Globals,
}

Wayland :: struct {
  width, height: int,
  default_width, default_height: int,
  running: bool,
  configured: bool,
  needs_realloc: bool,
  pixels: [^]u32,
  pixels_size: int,

  display: ^wl.display,
  compositor: ^wl.compositor,
  shm: ^wl.shm,
  xdg_wm_base: ^xdg.wm_base,
  surface: ^wl.surface,
  xdg_surface: ^xdg.surface,
  xdg_toplevel: ^xdg.toplevel,
  buffer: ^wl.buffer,

  registry_listener: wl.registry_listener,
  xdg_wm_base_listener: xdg.wm_base_listener,
  xdg_surface_listener: xdg.surface_listener,
  xdg_toplevel_listener: xdg.toplevel_listener,
  frame_listener: wl.callback_listener,
}
@(private)
default_wayland: Wayland

@(private)
w: ^Wayland = &default_wayland

Wayland_Config :: struct {
  default_width, default_height: int,
  default_window_title: string,
}

init :: proc(wayland: ^Wayland, config: Wayland_Config) -> (Error_Code) {
  if wayland != nil {
    w = wayland
  }
  w.default_width = config.default_width
  w.default_height = config.default_height

  w.running = true

  allocate_shm_file :: proc "c" (size: int) -> (linux.Fd) {
    fd, errno := linux.memfd_create("wayland-shm", { .CLOEXEC })
    if fd < 0 { return -1 }
    if linux.ftruncate(fd, i64(size)) < linux.Errno(0) {
      linux.close(fd)
      return -1
    }
    return fd
  }

  resize_buffer :: proc "c" () -> (bool) {
    if w.buffer != nil {
      wl.buffer_destroy(w.buffer)
      linux.munmap(w.pixels, uint(w.pixels_size))
    }

    stride := w.width * 4
    w.pixels_size = stride * w.height

    fd := allocate_shm_file(w.pixels_size)

    raw_px: rawptr
    e: linux.Errno
    raw_px, e = linux.mmap(uintptr(0), uint(w.pixels_size), { .READ, .WRITE }, { .SHARED }, fd, 0)
    if e != .NONE {
      return false
    }

    pool := wl.shm_create_pool(w.shm, int(fd), w.pixels_size)
    w.buffer = wl.shm_pool_create_buffer(pool, 0, w.width, w.height, stride, .argb8888)
    wl.shm_pool_destroy(pool)
    linux.close(fd)
    w.needs_realloc = false
    return true
  }

  draw_frame :: proc "c" (data: rawptr, callback: ^wl.callback, time: uint) {
    if callback != nil {
      wl.callback_destroy(callback)
    }

    if !w.configured { return }
    if w.needs_realloc {
      resize_buffer()
    }

    // Draw pixels 

    next_frame_callback := wl.surface_frame(w.surface)
    wl.callback_add_listener(next_frame_callback, &w.frame_listener, nil)

    wl.surface_damage_buffer(w.surface, 0, 0, w.width, w.height)
    wl.surface_attach(w.surface, w.buffer, 0, 0)
    wl.surface_commit(w.surface)
  }

  init_listeners: {
    compare_cstrings :: proc "c" (a, b: cstring) -> (bool) {
      a := transmute([^]u8) a
      b := transmute([^]u8) b
      i := 0
      for {
        if a[i] == 0 && b[i] == 0 {
          return true
        } else if a[i] != b[i] {
          return false
        }
        i += 1
      }
    }

    registry_global :: proc "c" (data: rawptr, registry: ^wl.registry, name: uint, interface: cstring, version: uint) {
      if compare_cstrings(interface, wl.compositor_interface.name) {
        w.compositor = auto_cast wl.registry_bind(registry, name, &wl.compositor_interface, 4)
      } else if compare_cstrings(interface, wl.shm_interface.name) {
        w.shm = auto_cast wl.registry_bind(registry, name, &wl.shm_interface, 1)
      } else if compare_cstrings(interface, xdg.wm_base_interface.name) {
        w.xdg_wm_base = auto_cast wl.registry_bind(registry, name, &xdg.wm_base_interface, 1)
        xdg.wm_base_add_listener(w.xdg_wm_base, &w.xdg_wm_base_listener, nil)
      }
    }
    registry_global_remove :: proc "c" (data: rawptr, registry: ^wl.registry, name: uint) {}

    w.registry_listener = {
      global = registry_global,
      global_remove = registry_global_remove,
    }

    xdg_toplevel_configure :: proc "c" (data: rawptr, toplevel: ^xdg.toplevel, width, height: int, array: wl.array) {
      if width == 0 && height == 0 {
        // Choose w/h 
        w.width = w.default_width
        w.height = w.default_height
      } else {
        // WM is forcing a specific size
        w.width = width
        w.height = height
        w.needs_realloc = true
      }
    }
    xdg_toplevel_close :: proc "c" (data: rawptr, toplevel: ^xdg.toplevel) {
      os.exit(0)
    }

    w.xdg_toplevel_listener = {
      configure = xdg_toplevel_configure,
      close = xdg_toplevel_close,
    }

    xdg_wm_base_pong :: proc "c" (data: rawptr, wm_base: ^xdg.wm_base, serial: uint) {
      xdg.wm_base_pong(wm_base, serial)
    }

    w.xdg_wm_base_listener = {
      ping = xdg_wm_base_pong,
    }

    xdg_surface_configure :: proc "c" (data: rawptr, surface: ^xdg.surface, serial: uint) {
      xdg.surface_ack_configure(surface, serial)

      if !w.configured {
        w.configured = true
        draw_frame(nil, nil, 0)
      }
    }

    w.xdg_surface_listener = {
      configure = xdg_surface_configure,
    }

    w.frame_listener = {
      done = draw_frame,
    }
  }

  w.display = wl.display_connect(nil)
  if w.display == nil {
    return .Could_Not_Connect
  }

  registry := wl.display_get_registry(w.display)
  wl.registry_add_listener(registry, &w.registry_listener, nil)
  wl.display_roundtrip(w.display)

  if w.compositor == nil || w.shm == nil || w.xdg_wm_base == nil {
    return .Could_Not_Obtain_Globals
  }

  w.surface = wl.compositor_create_surface(w.compositor)
  w.xdg_surface = xdg.wm_base_get_xdg_surface(w.xdg_wm_base, w.surface)
  xdg.surface_add_listener(w.xdg_surface, &w.xdg_surface_listener, nil)

  w.xdg_toplevel = xdg.surface_get_toplevel(w.xdg_surface)
  xdg.toplevel_add_listener(w.xdg_toplevel, &w.xdg_toplevel_listener, nil)
  xdg.toplevel_set_title(w.xdg_toplevel, strings.clone_to_cstring(config.default_window_title, context.temp_allocator))

  wl.surface_commit(w.surface)

  

  return .OK
}

mainloop :: proc(mainloop_proc: proc()) {
  for w.running && wl.display_dispatch(w.display) != -1 {
    if mainloop_proc != nil {
      mainloop_proc()
    }
  }
}
