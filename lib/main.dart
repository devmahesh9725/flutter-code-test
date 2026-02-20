import 'dart:ffi';
import 'dart:ui';
import 'dart:math' as math;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:ffi/ffi.dart';
import 'package:photo_manager/photo_manager.dart';
import 'native_bindings.dart' as native;

// --- Models ---

class ImageMetadata {
  final int sizeKB;
  final int width;
  final int height;
  final DateTime creationDate;

  ImageMetadata({
    required this.sizeKB,
    required this.width,
    required this.width,
    required this.width,
    required this.height,
    required this.creationDate,
  });

  int get sizeBucket => (sizeKB ~/ 100);
  int get resolutionBucket => ((width * height) ~/ 100000);
  int get dateBucket =>
      creationDate.millisecondsSinceEpoch ~/ (24 * 60 * 60 * 1000);

  String get categoryKey => '$sizeBucket-$resolutionBucket-$dateBucket';
}

enum AspectRatioClass { square, portrait, landscape }

enum BrightnessClass { dark, medium, bright }

class ImageCategory {
  final int sizeClass;
  final int sizeClass;
  final AspectRatioClass aspectRatio;
  final BrightnessClass brightness;

  ImageCategory({
    required this.sizeClass,
    required this.aspectRatio,
    required this.brightness,
  });

  static int calculateSizeClass(int bytes) {
    if (bytes < 10000) return 0;
    return (math.log(bytes) / math.ln10).floor().clamp(0, 9);
  }

  static AspectRatioClass calculateAspectRatio(int width, int height) {
    if (height == 0) return AspectRatioClass.square;
    double ratio = width / height;
    if (ratio > 1.2) return AspectRatioClass.landscape;
    if (ratio < 0.8) return AspectRatioClass.portrait;
    return AspectRatioClass.square;
  }

  static BrightnessClass calculateBrightness(List<int> hash) {
    int setBits = _countBits(hash[0]) + _countBits(hash[1]);
    if (setBits < 48) return BrightnessClass.bright;
    if (setBits > 80) return BrightnessClass.dark;
    if (setBits > 80) return BrightnessClass.dark;
    return BrightnessClass.medium;
  }

  static int _countBits(int n) {
    int count = 0;
    while (n > 0) {
      n &= (n - 1);
      count++;
    }
    return count;
  }

  String get key => '$sizeClass-${aspectRatio.index}-${brightness.index}';

  List<String> getAdjacentKeys() {
    List<String> keys = [key];
    for (int offset in [-1, 0, 1]) {
      int adjSize = (sizeClass + offset).clamp(0, 9);
      for (int bOffset in [-1, 0, 1]) {
        int adjBrightness = (brightness.index + bOffset).clamp(0, 2);
        keys.add('$adjSize-${aspectRatio.index}-$adjBrightness');
      }
    }
    return keys.toSet().toList();
  }
}

class DuplicateGroup {
  final AssetEntity mainAsset;
  final List<AssetEntity> duplicateAssets;
  final int similarity;
  final double accuracy;

  DuplicateGroup({
    required this.mainAsset,
    required this.duplicateAssets,
    required this.similarity,
    required this.accuracy,
  });
}

// --- FFI Callback Handling ---

// Top-level list to store results from the static FFI callback
final List<Map<String, dynamic>> _ffiResults = [];

void _nativeCallback(
  Pointer<Utf8> image1Ptr,
  Pointer<Utf8> image2Ptr,
  int similarity,
) {
  _ffiResults.add({
    'image1': image1Ptr.toDartString(),
    'image2': image2Ptr.toDartString(),
    'similarity': similarity,
  });
}

class ImageMatcher {
  /// Calculate 128-bit dual-dHash from raw RGBA (Extreme Accuracy)
  static Future<List<int>> calculateHash(AssetEntity entity) async {
    try {
      // Fetch 64x64 thumbnail for faster decoding while preserving 9x9 hash detail
      final Uint8List? encodedData = await entity.thumbnailDataWithSize(
        const ThumbnailSize(64, 64),
      );
      if (encodedData == nul l) return [0, 0];

      final ImmutableBuffer buffer = await ImmutableBuffer.fromUint8List(
        encodedData,
      );
      final ImageDescriptor descriptor = await ImageDescriptor.encoded(buffer);

      // We decode to 64x64 and let C++ handle the final area-averaging resize to 9x9
      final Codec codec = awaait descriptor.instantiateCodec(
        targetWidth: 64,
        targetHeight: 64,
      );
      final FrameInfo frameInfo = await codec.getNextFrame();
      final image = frameInfo.image;

      final ByteData? byteData = await image.toByteData(
        format: ImageByteFormat.rawRgba,
      );
      image.dispose();
      descriptor.dispose();
      buffer.dispose();
      if (byteData == null) return [0, 0];

      final rgbaPointer = malloc<Uint8>(byteData.lengthInBytes);
      rgbaPointer
          .asTypedList(byteData.lengthInBytes)
          .setAll(0, byteData.buffer.asUint8List());

      final hashPointer = malloc<native.Hash128>();
      try {
        // C++ now handles high-accuracy 64x64 -> 9x9 resize and hashing
        native.calculateImageHashSafe(rgbaPointer, 64, 64, hashPointer);
        return [hashPointer.ref.h, hashPointer.ref.v];
      } finally {
        malloc.free(rgbaPointer);
        malloc.free(hashPointer);
      }
    } catch (e) {
      return [0, 0];
    }
  }

  /// Calculate hashes for a batch of assets using native multi-threading
  static Future<List<List<int>>> calculateHashesBatch(
    List<AssetEntity> entities,
  ) async {
    final int count = entities.length;
    final List<List<int>> results = List.generate(count, (_) => [0, 0]);

    // Parallel decoding to RGBA buffers
    final List<Future<Uint8List?>> decodeFutures = entities.map((e) async {
      try {
        final data = await e.thumbnailDataWithSize(const ThumbnailSize(64, 64));
        if (data == null) return null;
        final buffer = await ImmutableBuffer.fromUint8List(data);
        final descriptor = await ImageDescriptor.encoded(buffer);
        final codec = await descriptor.instantiateCodec(
          targetWidth: 64,
          targetHeight: 64,
        );
        final frame = await codec.getNextFrame();
        final img = frame.image;
        final byteData = await img.toByteData(format: ImageByteFormat.rawRgba);
        img.dispose();
        descriptor.dispose();
        buffer.dispose();
        return byteData?.buffer.asUint8List();
      } catch (_) {
        return null;
      }
    }).toList();

    final List<Uint8List?> rgbaDataList = await Future.wait(decodeFutures);

    // Prepare native memory for batch processing
    final rgbaPointers = malloc<Pointer<Uint8>>(count);
    final hashArray = malloc<native.Hash128>(count);

    try {
      int validCount = 0;
      final List<int> validIndices = [];

      for (int i = 0; i < count; i++) {
        final data = rgbaDataList[i];
        if (data != null) {
          final ptr = malloc<Uint8>(data.length);
          ptr.asTypedList(data.length).setAll(0, data);
          rgbaPointers[validCount] = ptr;
          validIndices.add(i);
          validCount++;
        }
      }

      if (validCount > 0) {
        // Call multi-threaded C++ batch hashing
        native.calculateImageHashesBatchSafe(
          rgbaPointers,
          64,
          64,
          validCount,
          hashArray,
        );

        for (int i = 0; i < validCount; i++) {
          final originalIndex = validIndices[i];
          results[originalIndex] = [hashArray[i].h, hashArray[i].v];
        }
      }

      // Cleanup individual buffers
      for (int i = 0; i < validCount; i++) {
        malloc.free(rgbaPointers[i]);
      }
    } finally {
      malloc.free(rgbaPointers);
      malloc.free(hashArray);
    }

    return results;
  }

  static List<DuplicateGroup> findDuplicatesFast(
    List<AssetEntity> entities,
    List<List<int>> hashes,
    int threshold,
  ) {
    final List<DuplicateGroup> results = [];
    _ffiResults.clear();

    final int count = entities.length;
    final hashArray = malloc<native.Hash128>(count);
    for (int i = 0; i < count; i++) {
      hashArray[i].h = hashes[i][0];
      hashArray[i].v = hashes[i][1];
    }

    final pathArray = malloc<Pointer<Utf8>>(count);
    final Map<String, AssetEntity> pathToEntity = {};
    for (int i = 0; i < count; i++) {
      final path = "img_$i";
      pathArray[i] = path.toNativeUtf8();
      pathToEntity[path] = entities[i];
    }

    final callback = Pointer.fromFunction<native.DuplicatesCallbackNative>(
      _nativeCallback,
    );

    try {
      native.findDuplicatesSafe(
        hashArray,
        pathArray,
        count,
        threshold,
        callback,
      );

      final Set<String> assigned = {};
      final Map<String, List<Map<String, dynamic>>> potentialGroups = {};

      for (final r in _ffiResults) {
        final img1 = r['image1'] as String;
        potentialGroups.putIfAbsent(img1, () => []).add(r);
      }

      final sortedKeys = potentialGroups.keys.toList()
        ..sort(
          (a, b) =>
              potentialGroups[b]!.length.compareTo(potentialGroups[a]!.length),
        );

      for (final masterPath in sortedKeys) {
        if (assigned.contains(masterPath)) continue;

        final matches = potentialGroups[masterPath]!;
        final List<AssetEntity> currentDuplicates = [];
        int bestSim = 128; // Start with max distance

        for (final m in matches) {
          final targetPath = m['image2'] as String;
          if (!assigned.contains(targetPath)) {
            currentDuplicates.add(pathToEntity[targetPath]!);
            assigned.add(targetPath);
            int currentSim = m['similarity'] as int;
            if (currentSim < bestSim) bestSim = currentSim;
          }
        }

        if (currentDuplicates.isNotEmpty) {
          assigned.add(masterPath);
          double accuracy = ((128 - bestSim) / 128.0) * 100.0;

          // Only add if accuracy is above 90%
          if (accuracy >= 90.0) {
            results.add(
              DuplicateGroup(
                mainAsset: pathToEntity[masterPath]!,
                duplicateAssets: currentDuplicates,
                similarity: bestSim,
                accuracy: accuracy,
              ),
            );
          }
        }
      }

      // Sort results by accuracy descending
      results.sort((a, b) => b.accuracy.compareTo(a.accuracy));
    } finally {
      malloc.free(hashArray);
      for (int i = 0; i < count; i++) {
        malloc.free(pathArray[i]);
      }
      malloc.free(pathArray);
    }
    return results;
  }
}

// --- UI Components ---

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  SystemChrome.setSystemUIOverlayStyle(
    const SystemUiOverlayStyle(
      statusBarColor: Colors.transparent,
      statusBarIconBrightness: Brightness.light,
    ),
  );
  runApp(const MyApp());
}

class MyApp extends StatelessWidget {
  const MyApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Visionary - Duplicate Finder',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        useMaterial3: true,
        brightness: Brightness.dark,
        colorScheme: ColorScheme.fromSeed(
          seedColor: const Color(0xFF6366F1),
          brightness: Brightness.dark,
          primary: const Color(0xFF6366F1),
          secondary: const Color(0xFFEC4899),
          surface: const Color(0xFF0F172A),
        ),
        textTheme: const TextTheme(
          displayMedium: TextStyle(
            fontWeight: FontWeight.bold,
            letterSpacing: -1.0,
            color: Colors.white,
          ),
        ),
      ),
      home: const DuplicateFinderScreen(),
    );
  }
}

class DuplicateFinderScreen extends StatefulWidget {
  const DuplicateFinderScreen({super.key});

  @override
  State<DuplicateFinderScreen> createState() => _DuplicateFinderScreenState();
}

class _DuplicateFinderScreenState extends State<DuplicateFinderScreen>
    with SingleTickerProviderStateMixin {
  List<DuplicateGroup> duplicateGroups = [];
  bool isScanning = false;
  double progress = 0.0;
  int totalFound = 0;
  String statusMessage = "Ready to scan your device";

  // Timing Metrics
  double fetchTime = 0;
  double hashingTime = 0;
  double comparisonTime = 0;

  late AnimationController _pulseController;

  @override
  void initState() {
    super.initState();
    _pulseController = AnimationController(
      vsync: this,
      duration: const Duration(seconds: 2),
    )..repeat(reverse: true);
  }

  @override
  void dispose() {
    _pulseController.dispose();
    super.dispose();
  }

  int calculateOptimalBatchSize(int totalImages) {
    if (totalImages < 1000) return 200;
    if (totalImages < 5000) return 500;
    if (totalImages < 10000) return 1000;
    return 2000;
  }

  Map<String, List<AssetEntity>> categorizeByMetadata(
    List<AssetEntity> assets,
  ) {
    Map<String, List<AssetEntity>> categories = {};
    for (var asset in assets) {
      var metadata = ImageMetadata(
        sizeKB:
            (asset.width * asset.height * 3) ~/
            1024, // Approximation if real size is expensive
        width: asset.width,
        height: asset.height,
        creationDate: asset.createDateTime ?? DateTime.now(),
      );

      String key = metadata.categoryKey;
      categories.putIfAbsent(key, () => []).add(asset);

      // Add to adjacent categories (±1 for each dimension) for soft matching
      for (int sizeOffset in [-1, 0, 1]) {
        for (int resOffset in [-1, 0, 1]) {
          for (int dateOffset in [-1, 0, 1]) {
            if (sizeOffset == 0 && resOffset == 0 && dateOffset == 0) continue;
            String adjKey =
                '${metadata.sizeBucket + sizeOffset}-'
                '${metadata.resolutionBucket + resOffset}-'
                '${metadata.dateBucket + dateOffset}';
            categories.putIfAbsent(adjKey, () => []).add(asset);
          }
        }
      }
    }
    return categories;
  }

  Future<void> startScan() async {
    setState(() {
      isScanning = true;
      progress = 0.0;
      statusMessage = "Requesting permissions...";
      duplicateGroups.clear();
    });

    final PermissionState ps = await PhotoManager.requestPermissionExtend();
    if (ps != PermissionState.authorized && ps != PermissionState.limited) {
      if (!mounted) return;
      setState(() {
        isScanning = false;
        statusMessage = "Permission denied";
      });
      return;
    }

    setState(() {
      statusMessage = "Fetching image paths...";
      progress = 0.1;
    });

    final stopwatch = Stopwatch()..start();

    // Get only the "All" album for speed (Optimization)
    final List<AssetPathEntity> paths = await PhotoManager.getAssetPathList(
      type: RequestType.image,
      onlyAll: true,
    );

    if (paths.isEmpty) {
      if (!mounted) return;
      setState(() {
        isScanning = false;
        statusMessage = "No images found";
      });
      return;
    }

    // Optimized Discovery: Parallel Chunked Fetching with increased concurrency
    final int totalToFetch = 50000; // Increased to cover larger libraries
    final int chunkSize = 2500; // Smaller chunks for more parallel requests
    final List<Future<List<AssetEntity>>> fetchFutures = [];

    for (int i = 0; i < totalToFetch; i += chunkSize) {
      fetchFutures.add(
        paths[0].getAssetListRange(
          start: i,
          end: math.min(i + chunkSize, totalToFetch),
        ),
      );
    }

    final List<List<AssetEntity>> chunks = await Future.wait(fetchFutures);
    final List<AssetEntity> entities = chunks
        .expand((x) => x)
        .where((e) => e.type == AssetType.image)
        .toList();

    fetchTime = stopwatch.elapsedMilliseconds / 1000.0;
    stopwatch.reset();

    totalFound = entities.length;
    setState(() {
      statusMessage = "Categorizing $totalFound images...";
      progress = 0.2;
    });

    // Optimization 5 & 7: Metadata & Multi-dimensional Pre-filtering
    final categories = categorizeByMetadata(entities);

    final List<AssetEntity> filteredEntities = [];
    final Set<String> processedIds = {};

    // We'll also use categorization by aspect ratio and brightness if available
    // but for the initial scan, metadata is the strongest filter.
    categories.forEach((key, list) {
      if (list.length >= 2) {
        for (var asset in list) {
          if (!processedIds.contains(asset.id)) {
            filteredEntities.add(asset);
            processedIds.add(asset.id);
          }
        }
      }
    });

    // Optimization 4: Adaptive Batch Sizing
    final int batchSize = calculateOptimalBatchSize(filteredEntities.length);

    final List<List<int>> pHashes = List.generate(
      filteredEntities.length,
      (index) => [0, 0],
    );

    // Use batch hashing for significantly faster processing
    for (int i = 0; i < filteredEntities.length; i += batchSize) {
      final int end = (i + batchSize < filteredEntities.length)
          ? i + batchSize
          : filteredEntities.length;

      final List<AssetEntity> batchEntities = filteredEntities.sublist(i, end);

      // Native multi-threaded batch hashing
      final List<List<int>> batchResults =
          await ImageMatcher.calculateHashesBatch(batchEntities);

      for (int j = 0; j < batchResults.length; j++) {
        pHashes[i + j] = batchResults[j];
      }

      // Live update with optimized comparison
      if (i > 0 && i % batchSize == 0) {
        try {
          final tempGroups = ImageMatcher.findDuplicatesFast(
            filteredEntities.sublist(0, i + batchResults.length),
            pHashes.sublist(0, i + batchResults.length),
            12,
          );
          setState(() {
            duplicateGroups = tempGroups;
          });
        } catch (_) {}
      }

      setState(() {
        progress = 0.2 + (i / filteredEntities.length) * 0.7;
        statusMessage =
            "Hashing ${i + batchResults.length}/${filteredEntities.length} candidates...";
      });
    }

    hashingTime = stopwatch.elapsedMilliseconds / 1000.0;
    stopwatch.reset();

    setState(() {
      statusMessage = "Finalizing scan...";
      progress = 0.9;
    });

    try {
      duplicateGroups = ImageMatcher.findDuplicatesFast(
        filteredEntities,
        pHashes,
        12,
      );
    } catch (e) {}

    comparisonTime = stopwatch.elapsedMilliseconds / 1000.0;
    stopwatch.stop();

    if (!mounted) return;
    setState(() {
      progress = 1.0;
      isScanning = false;
      statusMessage = duplicateGroups.isEmpty
          ? "Scan complete. No duplicates found."
          : "Found ${duplicateGroups.length} duplicate sets";
    });
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Theme.of(context).colorScheme.surface,
      body: Stack(
        children: [
          // Background Gradient
          Positioned.fill(
            child: Container(
              decoration: BoxDecoration(
                gradient: RadialGradient(
                  center: Alignment.topRight,
                  radius: 1.5,
                  colors: [
                    Theme.of(
                      context,
                    ).colorScheme.primary.withValues(alpha: 0.15),
                    Colors.transparent,
                  ],
                ),
              ),
            ),
          ),

          SafeArea(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                _buildTimingBar(),
                _buildHeader(),
                _buildStats(),
                Expanded(child: _buildContent()),
              ],
            ),
          ),

          if (isScanning) _buildScanningOverlay(),
        ],
      ),
      floatingActionButton: !isScanning
          ? FloatingActionButton.extended(
              onPressed: startScan,
              label: const Text("Scan for Duplicates"),
              icon: const Icon(Icons.qr_code_scanner_rounded),
              backgroundColor: Theme.of(context).colorScheme.primary,
              foregroundColor: Colors.white,
            )
          : null,
      floatingActionButtonLocation: FloatingActionButtonLocation.centerFloat,
    );
  }

  Widget _buildTimingBar() {
    if (fetchTime == 0 && hashingTime == 0 && comparisonTime == 0) {
      return const SizedBox.shrink();
    }
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 24),
      decoration: BoxDecoration(
        color: Colors.white.withValues(alpha: 0.05),
        border: Border(
          bottom: BorderSide(color: Colors.white.withValues(alpha: 0.1)),
        ),
      ),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          _TimeMetricCompact(label: "Load", value: fetchTime),
          _TimeMetricCompact(label: "Hash", value: hashingTime),
          _TimeMetricCompact(label: "Match", value: comparisonTime),
        ],
      ),
    );
  }

  Widget _buildHeader() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(24, 20, 24, 0),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            "Visionary",
            style: TextStyle(
              fontSize: 14,
              fontWeight: FontWeight.w600,
              color: Theme.of(context).colorScheme.secondary,
              letterSpacing: 2.0,
            ),
          ),
          const SizedBox(height: 4),
          Text(
            "Clean Your Library",
            style: Theme.of(context).textTheme.displaySmall?.copyWith(
              fontWeight: FontWeight.bold,
              color: Colors.white,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildStats() {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 10),
      child: Column(
        children: [
          Row(
            children: [
              _StatTile(
                label: "Total Images",
                value: totalFound.toString(),
                icon: Icons.photo_library_outlined,
              ),
              const SizedBox(width: 16),
              _StatTile(
                label: "Duplicates",
                value: duplicateGroups.length.toString(),
                icon: Icons.copy_all_outlined,
                color: Theme.of(context).colorScheme.secondary,
              ),
            ],
          ),
          if (fetchTime > 0 || hashingTime > 0 || comparisonTime > 0) ...[
            const SizedBox(height: 16),
            Container(
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: Colors.white.withValues(alpha: 0.03),
                borderRadius: BorderRadius.circular(16),
                border: Border.all(color: Colors.white.withValues(alpha: 0.05)),
              ),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.spaceAround,
                children: [
                  _TimeMetric(label: "Load", value: fetchTime),
                  _TimeMetric(label: "Hash", value: hashingTime),
                  _TimeMetric(label: "Match", value: comparisonTime),
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildContent() {
    if (duplicateGroups.isEmpty) {
      if (isScanning) {
        return Center(
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              _buildLiveScanHeader(),
              const SizedBox(height: 16),
              Text(
                statusMessage,
                style: TextStyle(
                  color: Colors.white.withValues(alpha: 0.5),
                  fontSize: 14,
                ),
              ),
            ],
          ),
        );
      }
      return Center(
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Opacity(
              opacity: 0.2,
              child: Icon(
                Icons.image_search_rounded,
                size: 120,
                color: Theme.of(context).colorScheme.primary,
              ),
            ),
            const SizedBox(height: 24),
            Text(
              statusMessage,
              style: TextStyle(
                color: Colors.white.withValues(alpha: 0.5),
                fontSize: 16,
              ),
            ),
          ],
        ),
      );
    }

    return ListView.builder(
      padding: const EdgeInsets.only(bottom: 100, left: 16, right: 16),
      itemCount: duplicateGroups.length,
      itemBuilder: (context, index) {
        if (isScanning && index == 0) {
          return Column(
            children: [
              _buildLiveScanHeader(),
              _DuplicateGroupCard(
                group: duplicateGroups[index],
                onDeleted: () {
                  setState(() {
                    duplicateGroups.removeAt(index);
                  });
                },
              ),
            ],
          );
        }
        return _DuplicateGroupCard(
          group: duplicateGroups[index],
          onDeleted: () {
            setState(() {
              duplicateGroups.removeAt(index);
            });
          },
        );
      },
    );
  }

  Widget _buildLiveScanHeader() {
    return Container(
      width: double.infinity,
      margin: const EdgeInsets.only(top: 16, bottom: 8),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: Theme.of(context).colorScheme.primary.withValues(alpha: 0.1),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
          color: Theme.of(context).colorScheme.primary.withValues(alpha: 0.2),
        ),
      ),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          SizedBox(
            width: 16,
            height: 16,
            child: CircularProgressIndicator(
              strokeWidth: 2,
              valueColor: AlwaysStoppedAnimation<Color>(
                Theme.of(context).colorScheme.primary,
              ),
            ),
          ),
          const SizedBox(width: 12),
          const Text(
            "Live Scan: Showing results as they are found...",
            style: TextStyle(
              fontSize: 12,
              fontWeight: FontWeight.w600,
              color: Colors.white,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildScanningOverlay() {
    return Container(
      color: Colors.black.withValues(alpha: 0.85),
      child: Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ScaleTransition(
              scale: Tween(begin: 1.0, end: 1.1).animate(
                CurvedAnimation(
                  parent: _pulseController,
                  curve: Curves.easeInOut,
                ),
              ),
              child: Container(
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  boxShadow: [
                    BoxShadow(
                      color: Theme.of(
                        context,
                      ).colorScheme.primary.withValues(alpha: 0.5),
                      blurRadius: 30,
                      spreadRadius: 10,
                    ),
                  ],
                ),
                child: const Icon(
                  Icons.radar_rounded,
                  size: 80,
                  color: Colors.white,
                ),
              ),
            ),
            const SizedBox(height: 48),
            Text(
              "SCANNING DEVICES",
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.bold,
                letterSpacing: 3,
                color: Theme.of(context).colorScheme.primary,
              ),
            ),
            const SizedBox(height: 16),
            Text(
              statusMessage,
              style: const TextStyle(fontSize: 14, color: Colors.white70),
            ),
            const SizedBox(height: 32),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 60),
              child: ClipRRect(
                borderRadius: BorderRadius.circular(10),
                child: LinearProgressIndicator(
                  value: progress,
                  minHeight: 8,
                  backgroundColor: Colors.white.withValues(alpha: 0.1),
                  valueColor: AlwaysStoppedAnimation<Color>(
                    Theme.of(context).colorScheme.primary,
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _TimeMetric extends StatelessWidget {
  final String label;
  final double value;

  const _TimeMetric({required this.label, required this.value});

  @override
  Widget build(BuildContext context) {
    return Column(
      children: [
        Text(
          "${value.toStringAsFixed(2)}s",
          style: const TextStyle(
            fontSize: 14,
            fontWeight: FontWeight.bold,
            color: Colors.white,
          ),
        ),
        Text(
          label,
          style: TextStyle(
            fontSize: 10,
            color: Colors.white.withValues(alpha: 0.5),
            fontWeight: FontWeight.w500,
          ),
        ),
      ],
    );
  }
}

class _TimeMetricCompact extends StatelessWidget {
  final String label;
  final double value;

  const _TimeMetricCompact({required this.label, required this.value});

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        Text(
          "$label: ",
          style: TextStyle(
            fontSize: 11,
            color: Colors.white.withValues(alpha: 0.5),
            fontWeight: FontWeight.w500,
          ),
        ),
        Text(
          "${value.toStringAsFixed(2)}s",
          style: const TextStyle(
            fontSize: 11,
            fontWeight: FontWeight.bold,
            color: Colors.white,
          ),
        ),
      ],
    );
  }
}

class _StatTile extends StatelessWidget {
  final String label;
  final String value;
  final IconData icon;
  final Color? color;

  const _StatTile({
    required this.label,
    required this.value,
    required this.icon,
    this.color,
  });

  @override
  Widget build(BuildContext context) {
    final themeColor = color ?? Theme.of(context).colorScheme.primary;
    return Expanded(
      child: Container(
        padding: const EdgeInsets.all(16),
        decoration: BoxDecoration(
          color: Colors.white.withValues(alpha: 0.05),
          borderRadius: BorderRadius.circular(20),
          border: Border.all(color: Colors.white.withValues(alpha: 0.1)),
        ),
        child: Row(
          children: [
            Container(
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: themeColor.withValues(alpha: 0.1),
                borderRadius: BorderRadius.circular(12),
              ),
              child: Icon(icon, color: themeColor, size: 20),
            ),
            const SizedBox(width: 12),
            Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  value,
                  style: const TextStyle(
                    fontSize: 20,
                    fontWeight: FontWeight.bold,
                    color: Colors.white,
                  ),
                ),
                Text(
                  label,
                  style: TextStyle(
                    fontSize: 12,
                    color: Colors.white.withValues(alpha: 0.5),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

class _DuplicateGroupCard extends StatelessWidget {
  final DuplicateGroup group;
  final VoidCallback onDeleted;

  const _DuplicateGroupCard({required this.group, required this.onDeleted});

  @override
  Widget build(BuildContext context) {
    return Container(
      margin: const EdgeInsets.only(bottom: 20),
      decoration: BoxDecoration(
        color: Colors.white.withValues(alpha: 0.05),
        borderRadius: BorderRadius.circular(24),
        border: Border.all(color: Colors.white.withValues(alpha: 0.1)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // Group Header
          Padding(
            padding: const EdgeInsets.all(16),
            child: Row(
              children: [
                const Icon(
                  Icons.collections_outlined,
                  size: 18,
                  color: Colors.white54,
                ),
                const SizedBox(width: 8),
                Text(
                  "${group.duplicateAssets.length + 1} Similar Images Found",
                  style: const TextStyle(
                    fontWeight: FontWeight.w600,
                    fontSize: 14,
                    color: Colors.white70,
                  ),
                ),
                const Spacer(),
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 4,
                  ),
                  decoration: BoxDecoration(
                    color: group.accuracy > 98
                        ? Colors.green.withValues(alpha: 0.15)
                        : Colors.blue.withValues(alpha: 0.15),
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Text(
                    "${group.accuracy.toStringAsFixed(0)}% Accuracy",
                    style: TextStyle(
                      color: group.accuracy > 98
                          ? Colors.greenAccent
                          : Colors.blueAccent,
                      fontSize: 12,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                ),
              ],
            ),
          ),

          // Images Grid
          SizedBox(
            height: 180,
            child: ListView(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.symmetric(horizontal: 16),
              children: [
                _ImageTile(asset: group.mainAsset, isMain: true),
                ...group.duplicateAssets.map(
                  (asset) => _ImageTile(asset: asset),
                ),
              ],
            ),
          ),

          // Actions
          Padding(
            padding: const EdgeInsets.all(16),
            child: Row(
              children: [
                Expanded(
                  child: TextButton.icon(
                    onPressed: onDeleted,
                    icon: const Icon(
                      Icons.delete_sweep_outlined,
                      size: 18,
                      color: Colors.redAccent,
                    ),
                    label: const Text(
                      "Keep Only Original",
                      style: TextStyle(color: Colors.redAccent),
                    ),
                    style: TextButton.styleFrom(
                      padding: const EdgeInsets.symmetric(vertical: 12),
                      backgroundColor: Colors.redAccent.withValues(alpha: 0.1),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(12),
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 12),
                IconButton.filledTonal(
                  onPressed: () {},
                  icon: const Icon(Icons.remove_red_eye_outlined),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _ImageTile extends StatelessWidget {
  final AssetEntity asset;
  final bool isMain;

  const _ImageTile({required this.asset, this.isMain = false});

  @override
  Widget build(BuildContext context) {
    return Container(
      width: 140,
      margin: const EdgeInsets.only(right: 12),
      decoration: BoxDecoration(borderRadius: BorderRadius.circular(16)),
      child: Stack(
        fit: StackFit.expand,
        children: [
          ClipRRect(
            borderRadius: BorderRadius.circular(16),
            child: _ThumbnailWidget(asset: asset),
          ),
          if (isMain)
            Positioned(
              top: 8,
              left: 8,
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                decoration: BoxDecoration(
                  color: Theme.of(context).colorScheme.primary,
                  borderRadius: BorderRadius.circular(4),
                ),
                child: const Text(
                  "ORIGINAL",
                  style: TextStyle(
                    fontSize: 8,
                    fontWeight: FontWeight.bold,
                    color: Colors.white,
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class _ThumbnailWidget extends StatelessWidget {
  final AssetEntity asset;

  const _ThumbnailWidget({required this.asset});

  @override
  Widget build(BuildContext context) {
    return FutureBuilder<Uint8List?>(
      future: asset.thumbnailDataWithSize(const ThumbnailSize(280, 280)),
      builder: (context, snapshot) {
        if (snapshot.connectionState == ConnectionState.done &&
            snapshot.data != null) {
          return Image.memory(
            snapshot.data!,
            fit: BoxFit.cover,
            cacheWidth: 280,
          );
        }
        return Container(
          color: Colors.white.withValues(alpha: 0.05),
          child: const Center(
            child: SizedBox(
              width: 20,
              height: 20,
              child: CircularProgressIndicator(strokeWidth: 2),
            ),
          ),
        );
      },
    );
  }
}
