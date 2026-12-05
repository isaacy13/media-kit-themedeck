/// This file is a part of media_kit (https://github.com/media-kit/media-kit).
///
/// Copyright © 2021 & onwards, Hitesh Kumar Saini <saini123hitesh@gmail.com>.
/// All rights reserved.
/// Use of this source code is governed by MIT license that can be found in the LICENSE file.
import 'dart:async';
import 'dart:ffi';
import 'dart:io';
import 'package:synchronized/synchronized.dart';

import 'package:media_kit/ffi/src/allocation.dart';
import 'package:media_kit/ffi/src/utf16.dart';
import 'package:media_kit/ffi/src/utf8.dart';
import 'package:media_kit/src/values.dart';

/// Callback invoked to notify about the released references.
typedef NativeReferenceHolderCallback = void Function(List<Pointer<Void>>);

/// {@template native_reference_holder}
///
/// NativeReferenceHolder
/// ---------------------
/// Holds references to [Pointer<generated.mpv_handle>]s created during the application runtime, while running in debug mode.
/// These references can be used to dispose the [Pointer<generated.mpv_handle>]s when they are no longer needed i.e. upon hot-restart.
///
/// {@endtemplate}
class NativeReferenceHolder {
  /// Maximum number of references that can be held.
  static const int kReferenceBufferSize = 512;

  /// Singleton instance.
  static final NativeReferenceHolder instance = NativeReferenceHolder._();

  /// Whether the [instance] is initialized.
  static bool initialized = false;

  /// {@macro native_reference_holder}
  NativeReferenceHolder._();

  /// Initializes the instance.
  static void ensureInitialized(NativeReferenceHolderCallback callback) {
    if (!kDebugMode) return;
    if (initialized) return;
    initialized = true;
    instance._ensureInitialized(callback);
  }

  void _ensureInitialized(NativeReferenceHolderCallback callback) async {
    // "<process ID>:<address>": a process this one started inherits the
    // variable, but not the buffer
    final saved = (_ProcessVariable.read(kVariable) ?? '').split(':');
    final address =
        saved.length == 2 && saved[0] == '$pid' ? int.tryParse(saved[1]) : null;
    if (address == null || address == 0) {
      // Allocate reference buffer.
      _referenceBuffer = calloc<IntPtr>(kReferenceBufferSize);
      final address = _referenceBuffer.address;
      _ProcessVariable.write(kVariable, '$pid:$address');
      print('$kTag Allocated $address');
    } else {
      // Locate reference buffer, allocated before a hot-restart.
      _referenceBuffer = Pointer<IntPtr>.fromAddress(address);
      print('$kTag Located $address');
    }

    final references = <Pointer<Void>>[];

    for (int i = 0; i < kReferenceBufferSize; i++) {
      final referencePtr = _referenceBuffer + i;
      final referenceAddress = referencePtr.value;
      referencePtr.value = 0;
      if (referenceAddress != 0) {
        references.add(Pointer.fromAddress(referenceAddress));
      }
    }

    callback(references);

    _completer.complete();
  }

  /// Saves the reference.
  Future<void> add(Pointer reference) async {
    if (!initialized) return;
    if (reference == nullptr) return;
    await _completer.future;
    return _lock.synchronized(() async {
      for (int i = 0; i < kReferenceBufferSize; i++) {
        final referenceValue = _referenceBuffer + i;
        final referencePtr = Pointer.fromAddress(referenceValue.value);
        // NOTE: Do not compare .value with .address. Bad things may happen on 32-bit systems.
        if (referencePtr.address == 0) {
          referenceValue.value = reference.address;
          break;
        }
      }
    });
  }

  /// Removes the reference.
  Future<void> remove(Pointer reference) async {
    if (!initialized) return;
    if (reference == nullptr) return;
    await _completer.future;
    return _lock.synchronized(() async {
      for (int i = 0; i < kReferenceBufferSize; i++) {
        final referenceValue = _referenceBuffer + i;
        final referencePtr = Pointer.fromAddress(referenceValue.value);
        // NOTE: Do not compare .value with .address. Bad things may happen on 32-bit systems.
        if (referencePtr.address == reference.address) {
          referenceValue.value = 0;
          break;
        }
      }
    });
  }

  /// [Lock] used to synchronize access to the reference buffer.
  final Lock _lock = Lock();

  /// [Completer] used to wait for the reference buffer to be allocated.
  final Completer<void> _completer = Completer<void>();

  /// The variable of this process's environment holding the address of the
  /// reference buffer, which must outlive a hot-restart, after the ID of the
  /// process that allocated it.
  static const String kVariable = 'MEDIA_KIT_NATIVE_REFERENCE_HOLDER';

  /// [Pointer] to the reference buffer.
  late final Pointer<IntPtr> _referenceBuffer;

  static const String kTag = 'media_kit: NativeReferenceHolder:';
}

/// A variable of this process's own environment, read and written in place
/// (unlike [Platform.environment], a copy taken once per isolate).
///
/// It outlives a hot-restart, which starts a new isolate in the same process,
/// but not the process. A file named after the process ID, which held the
/// buffer's address before, outlived it: Windows reuses process IDs, and a
/// later process given the same ID read an address from another process and
/// crashed as it started.
abstract class _ProcessVariable {
  static String? read(String name) {
    if (Platform.isWindows) {
      final get = DynamicLibrary.open('kernel32.dll').lookupFunction<
          Uint32 Function(Pointer<Utf16>, Pointer<Utf16>, Uint32),
          int Function(
              Pointer<Utf16>, Pointer<Utf16>, int)>('GetEnvironmentVariableW');
      const capacity = 64;
      final key = name.toNativeUtf16(allocator: calloc);
      final value = calloc<Uint16>(capacity);
      try {
        final length = get(key, value.cast(), capacity);
        if (length == 0 || length >= capacity) return null;
        return value.cast<Utf16>().toDartString(length: length);
      } finally {
        calloc.free(key);
        calloc.free(value);
      }
    }
    final getenv = DynamicLibrary.process().lookupFunction<
        Pointer<Utf8> Function(Pointer<Utf8>),
        Pointer<Utf8> Function(Pointer<Utf8>)>('getenv');
    final key = name.toNativeUtf8(allocator: calloc);
    try {
      final value = getenv(key);
      return value == nullptr ? null : value.toDartString();
    } finally {
      calloc.free(key);
    }
  }

  static void write(String name, String value) {
    if (Platform.isWindows) {
      final set = DynamicLibrary.open('kernel32.dll').lookupFunction<
          Int32 Function(Pointer<Utf16>, Pointer<Utf16>),
          int Function(
              Pointer<Utf16>, Pointer<Utf16>)>('SetEnvironmentVariableW');
      final key = name.toNativeUtf16(allocator: calloc);
      final text = value.toNativeUtf16(allocator: calloc);
      try {
        set(key, text);
      } finally {
        calloc.free(key);
        calloc.free(text);
      }
      return;
    }
    final setenv = DynamicLibrary.process().lookupFunction<
        Int32 Function(Pointer<Utf8>, Pointer<Utf8>, Int32),
        int Function(Pointer<Utf8>, Pointer<Utf8>, int)>('setenv');
    final key = name.toNativeUtf8(allocator: calloc);
    final text = value.toNativeUtf8(allocator: calloc);
    try {
      setenv(key, text, 1);
    } finally {
      calloc.free(key);
      calloc.free(text);
    }
  }
}
