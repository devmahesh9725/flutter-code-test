import 'dart:ffi';
import 'dart:io';
import 'package:ffi/ffi.dart';

// 128-bit Hash Structure
final class Hash128 extends Struct {
  @Int64()
  external int h;
  @Int64()
  external int v;
}

typedef CalculateHashNative =
    Void Function(
      Pointer<Uint8> rgba,
      Int32 width,
      Int32 height,
      Pointer<Hash128> outHash,
    );
typedef CalculateHashDart =
    void Function(
      Pointer<Uint8> rgba,
      int width,
      int height,
      Pointer<Hash128> outHash,
    );

typedef CalculateHashBatchNative =
    Void Function(
      Pointer<Pointer<Uint8>> rgbaArray,
      Int32 width,
      Int32 height,
      Int32 count,
      Pointer<Hash128> outHashes,
    );
typedef CalculateHashBatchDart =
    void Function(
      Pointer<Pointer<Uint8>> rgbaArray,
      int width,
      int height,
      int count,
      Pointer<Hash128> outHashes,
    );

typedef DuplicatesCallbackNative =
    Void Function(Pointer<Utf8> image1, Pointer<Utf8> image2, Int32 similarity);

typedef FindDuplicatesNative =
    Void Function(
      Pointer<Hash128> hashes,
      Pointer<Pointer<Utf8>> paths,
      Int32 count,
      Int32 threshold,
      Pointer<NativeFunction<DuplicatesCallbackNative>> callback,
    );

typedef FindDuplicatesDart =
    void Function(
      Pointer<Hash128> hashes,
      Pointer<Pointer<Utf8>> paths,
      int count,
      int threshold,
      Pointer<NativeFunction<DuplicatesCallbackNative>> callback,
    );

final DynamicLibrary nativeLib = Platform.isAndroid
    ? DynamicLibrary.open("libimage_matcher.so")
    : DynamicLibrary.process();

final CalculateHashDart _calculateHash = nativeLib
    .lookup<NativeFunction<CalculateHashNative>>("calculateImageHash128")
    .asFunction();

final CalculateHashBatchDart _calculateHashBatch = nativeLib
    .lookup<NativeFunction<CalculateHashBatchNative>>(
      "calculateImageHashesBatch",
    )
    .asFunction();

final FindDuplicatesDart _findDuplicates = nativeLib
    .lookup<NativeFunction<FindDuplicatesNative>>("findDuplicates128")
    .asFunction();

// Safe wrappers
void calculateImageHashSafe(
  Pointer<Uint8> rgba,
  int width,
  int height,
  Pointer<Hash128> outHash,
) {
  _calculateHash(rgba, width, height, outHash);
}

void calculateImageHashesBatchSafe(
  Pointer<Pointer<Uint8>> rgbaArray,
  int width,
  int height,
  int count,
  Pointer<Hash128> outHashes,
) {
  _calculateHashBatch(rgbaArray, width, height, count, outHashes);
}

void findDuplicatesSafe(
  Pointer<Hash128> hashes,
  Pointer<Pointer<Utf8>> paths,
  int count,
  int threshold,
  Pointer<NativeFunction<DuplicatesCallbackNative>> callback,
) {
  _findDuplicates(hashes, paths, count, threshold, callback);
}
