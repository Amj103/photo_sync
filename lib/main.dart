import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:nsd/nsd.dart';
import 'package:http/http.dart' as http;
import 'package:photo_manager/photo_manager.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:percent_indicator/percent_indicator.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:network_info_plus/network_info_plus.dart';
import 'package:flutter_background_service/flutter_background_service.dart';
import 'package:image_picker/image_picker.dart';

Future<void> initializeService() async {
  final service = FlutterBackgroundService();

  await service.configure(
    androidConfiguration: AndroidConfiguration(
      onStart: onStart,
      autoStart: true,
      isForegroundMode: true,
      foregroundServiceNotificationId: 888,
      initialNotificationTitle: 'Photo Sync Active',
      initialNotificationContent: 'Syncing your folders...',
    ),
    iosConfiguration: IosConfiguration(),
  );
}

@pragma('vm:entry-point')
void onStart(ServiceInstance service) async {
  // Background logic runs here
  Timer.periodic(const Duration(minutes: 15), (timer) async {
     print("Background sync running...");
     // Note: To make background sync fully functional, you would need to 
     // duplicate the sync logic here or share it. 
     // For now, this keeps the service alive.
  });
}

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await initializeService(); 
  runApp(const MaterialApp(
    debugShowCheckedModeBanner: false,
    home: FullScanSyncApp(),
  ));
}

class FullScanSyncApp extends StatefulWidget {
  const FullScanSyncApp({super.key});
  @override
  State<FullScanSyncApp> createState() => _FullScanSyncAppState();
}

class _FullScanSyncAppState extends State<FullScanSyncApp> with WidgetsBindingObserver {
  String _status = "System Idle";
  String? _serverIp;
  int? _serverPort;
  bool _isSyncing = false;
  
  // HOME GROUP: Store multiple trusted SSIDs
  Set<String> _homeGroupSsids = {}; 
  
  String? _currentSsid; 
  double _progress = 0.0;
  List<AssetPathEntity> _allAlbums = [];
  Set<String> _selectedAlbumIds = {}; 
  int _statFound = 0;
  int _statSent = 0;
  int _statSkipped = 0;
  List<String> _cachedServerFiles = [];
  DateTime? _lastCacheTime;
  final List<String> _logs = [];
  final ScrollController _terminalScroll = ScrollController();
  Discovery? _discovery;
  Timer? _wifiCheckTimer;
  final NetworkInfo _networkInfo = NetworkInfo();
  
  // MANUAL UPLOAD: Image Picker
  final ImagePicker _picker = ImagePicker();

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _loadSettings();
    _startEverything();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _stopScanning();
    _wifiCheckTimer?.cancel();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) _startEverything();
  }

  void _log(String message) {
    if (!mounted) return;
    setState(() {
      String time = "${DateTime.now().hour}:${DateTime.now().minute}:${DateTime.now().second}";
      _logs.add("[$time] $message");
    });
    Future.delayed(const Duration(milliseconds: 100), () {
      if (_terminalScroll.hasClients) {
        _terminalScroll.jumpTo(_terminalScroll.position.maxScrollExtent);
      }
    });
  }

  Future<void> _loadSettings() async {
    final prefs = await SharedPreferences.getInstance();
    setState(() {
      // Load Home Group
      List<String>? savedSsids = prefs.getStringList('home_group_ssids');
      if (savedSsids != null) _homeGroupSsids = savedSsids.toSet();
      
      // Load Selected Albums
      List<String>? savedAlbums = prefs.getStringList('selected_albums');
      if (savedAlbums != null) _selectedAlbumIds = savedAlbums.toSet();
    });
  }

  Future<void> _saveSettings() async {
    final prefs = await SharedPreferences.getInstance();
    // Save Home Group
    await prefs.setStringList('home_group_ssids', _homeGroupSsids.toList());
    await prefs.setStringList('selected_albums', _selectedAlbumIds.toList());
  }

  void _startEverything() {
    _wifiCheckTimer?.cancel();
    _wifiCheckTimer = Timer.periodic(const Duration(seconds: 5), (timer) async {
      await _checkWifi();
      if (_serverIp != null && !_isSyncing && _selectedAlbumIds.isNotEmpty) {
        if (_isWifiTrusted()) {
          _syncSelectedFolders();
        }
      } else if (_serverIp == null) {
        _startScanning();
      }
    });
  }

  Future<void> _checkWifi() async {
    if (!await Permission.location.isGranted) await Permission.location.request();
    String? wifiName = await _networkInfo.getWifiName();
    if (wifiName != null) wifiName = wifiName.replaceAll('"', '');
    if (mounted) {
      setState(() => _currentSsid = wifiName);
      if (!_isWifiTrusted()) {
        _status = "⚠️ RESTRICTED: Not in Home Group";
      }
    }
  }

  bool _isWifiTrusted() {
    // If no Home Group is set, we treat it as open/trusted (or return false to lock it)
    if (_homeGroupSsids.isEmpty) return true; 
    if (_currentSsid == null) return false;
    // Check if current SSID is in our allowed set
    return _homeGroupSsids.contains(_currentSsid);
  }

  Future<void> _startScanning() async {
    if (_discovery != null) return;
    try {
      _discovery = await startDiscovery('_photobackup._tcp');
      _discovery!.addListener(() {
        for (var service in _discovery!.services) {
          if (service.name != null && service.name!.contains("MyBackupServer")) {
            if (service.addresses != null && service.addresses!.isNotEmpty) {
              _stopScanning();
              if (mounted) {
                setState(() {
                  _serverIp = service.addresses!.first.address;
                  _serverPort = service.port;
                  _status = "🟢 ONLINE: Connected to PC";
                });
                _log("Connected to ${_serverIp}:${_serverPort}");
                _lastCacheTime = null; 
                _fetchAlbums(); 
              }
            }
          }
        }
      });
    } catch (e) { }
  }

  Future<void> _stopScanning() async {
    if (_discovery != null) {
      await stopDiscovery(_discovery!);
      _discovery = null;
    }
  }

  Future<void> _fetchAlbums() async {
    final PermissionState ps = await PhotoManager.requestPermissionExtend();
    if (!ps.isAuth && !ps.hasAccess) return;
    List<AssetPathEntity> albums = await PhotoManager.getAssetPathList(type: RequestType.image);
    List<AssetPathEntity> filtered = [];
    for (var a in albums) if (!a.isAll) filtered.add(a);
    if (mounted) setState(() => _allAlbums = filtered);
  }

  // --- MANUAL UPLOAD LOGIC ---
  Future<void> _pickAndUploadManual() async {
    if (_serverIp == null) {
      _log("❌ Cannot upload: Not connected to PC");
      return;
    }

    final List<XFile> images = await _picker.pickMultiImage();
    if (images.isEmpty) return;

    _log("📤 Manual sync started for ${images.length} files...");
    int success = 0;

    for (var image in images) {
      File file = File(image.path);
      // Hardcoded folder name for manual uploads
      bool ok = await _uploadFile(file, "Manual Uploads");
      if (ok) success++;
    }

    _log("✅ Manual upload finished. Sent $success files.");
  }

  // --- AUTO SYNC LOGIC ---
  Future<void> _syncSelectedFolders() async {
    if (_serverIp == null || _selectedAlbumIds.isEmpty) return;
    setState(() { _isSyncing = true; });

    bool shouldFetchFromServer = _lastCacheTime == null || 
                                 DateTime.now().difference(_lastCacheTime!) > const Duration(minutes: 5);

    if (shouldFetchFromServer) {
      _log("Refreshing file list from Server...");
      try {
        final response = await http.get(Uri.parse('http://$_serverIp:$_serverPort/existing-files'))
            .timeout(const Duration(seconds: 5));
        if (response.statusCode == 200) {
          final data = jsonDecode(response.body);
          setState(() {
            _cachedServerFiles = List<String>.from(data['files']);
            _lastCacheTime = DateTime.now();
          });
          _log("Cache updated. Server has ${_cachedServerFiles.length} files.");
        }
      } catch (e) {
        _log("⚠️ Server check failed. Using old cache.");
      }
    }

    List<Map<String, dynamic>> queue = [];
    int skippedCount = 0;

    for (var album in _allAlbums) {
      if (!_selectedAlbumIds.contains(album.id)) continue;
      int totalCount = await album.assetCountAsync;
      int pageSize = 500;
      for (int i = 0; i < totalCount; i += pageSize) {
        int end = (i + pageSize < totalCount) ? i + pageSize : totalCount;
        List<AssetEntity> photos = await album.getAssetListRange(start: i, end: end);
        for (var photo in photos) {
          String? title = await photo.title;
          if (title != null && !_cachedServerFiles.contains(title)) {
              queue.add({'photo': photo, 'folder': album.name});
          } else {
              skippedCount++;
          }
        }
      }
    }

    setState(() {
      _statFound = queue.length;
      _statSkipped = skippedCount;
    });

    if (queue.isEmpty) {
      if (mounted) setState(() { _isSyncing = false; _status = "💤 IDLE: No new files"; });
      return;
    }

    _log("Found ${queue.length} new files. Starting upload...");
    setState(() { _status = "🔄 UPLOADING..."; _progress = 0.0; _statSent = 0; });

    int batchSize = 4;
    for (int i = 0; i < queue.length; i += batchSize) {
      if (!_isWifiTrusted()) { _log("ABORT: Wi-Fi Changed"); break; }
      int end = (i + batchSize < queue.length) ? i + batchSize : queue.length;
      var batch = queue.sublist(i, end);
      var futures = batch.map((item) async {
        File? file = await (item['photo'] as AssetEntity).file;
        if (file != null) {
          String name = await (item['photo'] as AssetEntity).title ?? "Unknown";
          bool ok = await _uploadFile(file, item['folder']);
          if(ok) {
              _cachedServerFiles.add(name); 
              return true;
          }
        }
        return false;
      }).toList();

      var results = await Future.wait(futures);
      for (var r in results) if (r) _statSent++;
      if (mounted) setState(() => _progress = (i + batch.length) / queue.length);
    }

    if (mounted) {
      setState(() { _isSyncing = false; _status = "✅ COMPLETE"; });
      _log("Batch finished. Sent: $_statSent");
    }
  }

  Future<bool> _uploadFile(File file, String folder) async {
    try {
      final uri = Uri.parse('http://$_serverIp:$_serverPort/upload');
      var request = http.MultipartRequest('POST', uri);
      request.files.add(await http.MultipartFile.fromPath('file', file.path));
      request.fields['folder'] = folder;
      var response = await request.send();
      if (response.statusCode == 200) {
        await response.stream.drain();
        return true;
      }
    } catch (e) { return false; }
    return false;
  }

  Widget _buildStatCard(String label, String value, Color color) {
    return Expanded(
      child: Container(
        margin: const EdgeInsets.all(5),
        padding: const EdgeInsets.all(15),
        decoration: BoxDecoration(color: const Color(0xFF2C2C2C), borderRadius: BorderRadius.circular(10)),
        child: Column(
          children: [
            Text(value, style: TextStyle(fontSize: 22, fontWeight: FontWeight.bold, color: color)),
            const SizedBox(height: 5),
            Text(label, style: const TextStyle(fontSize: 10, color: Colors.grey)),
          ],
        ),
      ),
    );
  }

  void _showFolderSelector() {
    showModalBottomSheet(
      context: context,
      backgroundColor: const Color(0xFF1F1F1F),
      builder: (ctx) {
        return StatefulBuilder(
          builder: (context, setModalState) {
            return Column(
              children: [
                const Padding(
                  padding: EdgeInsets.all(15.0),
                  child: Text("Select Folders to Monitor", style: TextStyle(color: Colors.white, fontSize: 18, fontWeight: FontWeight.bold)),
                ),
                Expanded(
                  child: ListView.builder(
                    itemCount: _allAlbums.length,
                    itemBuilder: (ctx, i) {
                      final album = _allAlbums[i];
                      final isSelected = _selectedAlbumIds.contains(album.id);
                      return CheckboxListTile(
                        title: Text(album.name, style: const TextStyle(color: Colors.white)),
                        subtitle: FutureBuilder<int>(
                          future: album.assetCountAsync,
                          builder: (c, s) => Text("${s.data ?? 0} photos", style: const TextStyle(color: Colors.grey, fontSize: 10)),
                        ),
                        value: isSelected,
                        activeColor: Colors.deepPurpleAccent,
                        checkColor: Colors.white,
                        onChanged: (bool? val) {
                          setState(() {
                             if (val == true) _selectedAlbumIds.add(album.id);
                             else _selectedAlbumIds.remove(album.id);
                          });
                          setModalState((){}); 
                          _saveSettings();
                        },
                      );
                    },
                  ),
                ),
              ],
            );
          }
        );
      }
    );
  }

  @override
  Widget build(BuildContext context) {
    bool isTrusted = _isWifiTrusted();

    return MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: ThemeData.dark().copyWith(
        scaffoldBackgroundColor: const Color(0xFF121212),
        primaryColor: Colors.deepPurpleAccent,
        appBarTheme: const AppBarTheme(backgroundColor: Color(0xFF1F1F1F)),
      ),
      home: Scaffold(
        appBar: AppBar(
          title: const Text("Full Scan Console"),
          actions: [
            IconButton(
              icon: const Icon(Icons.add_photo_alternate),
              onPressed: _pickAndUploadManual,
              tooltip: "Manual Backup",
            ),
            IconButton(
              icon: const Icon(Icons.folder_open),
              onPressed: _showFolderSelector,
              tooltip: "Select Folders",
            )
          ],
        ),
        body: Column(
          children: [
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 15),
              color: isTrusted ? Colors.green.withOpacity(0.1) : Colors.red.withOpacity(0.1),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text("NET: ${_currentSsid ?? 'Unknown'}", style: const TextStyle(fontWeight: FontWeight.bold)),
                      Text(_status, style: TextStyle(color: isTrusted ? Colors.greenAccent : Colors.redAccent, fontSize: 12)),
                    ],
                  ),
                  OutlinedButton(
                    onPressed: () {
                      if (_currentSsid == null) return;
                      setState(() {
                        if (_homeGroupSsids.contains(_currentSsid)) {
                          _homeGroupSsids.remove(_currentSsid);
                          _log("Removed $_currentSsid from Home Group");
                        } else {
                          _homeGroupSsids.add(_currentSsid!);
                          _log("Added $_currentSsid to Home Group");
                        }
                      });
                      _saveSettings();
                    },
                    style: OutlinedButton.styleFrom(
                      side: BorderSide(color: isTrusted ? Colors.green : Colors.grey),
                    ),
                    child: Text(
                      _homeGroupSsids.contains(_currentSsid) ? "IN HOME GROUP" : "ADD TO HOME GROUP",
                      style: TextStyle(color: isTrusted ? Colors.green : Colors.grey),
                    ),
                  )
                ],
              ),
            ),

            Padding(
              padding: const EdgeInsets.all(10.0),
              child: Row(
                children: [
                  _buildStatCard("FOUND", "$_statFound", Colors.blueAccent),
                  _buildStatCard("SENT", "$_statSent", Colors.greenAccent),
                  _buildStatCard("SKIPPED", "$_statSkipped", Colors.orangeAccent),
                ],
              ),
            ),

            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 10),
              child: LinearPercentIndicator(
                lineHeight: 25.0,
                percent: _progress,
                center: Text("${(_progress * 100).toInt()}%", style: const TextStyle(fontWeight: FontWeight.bold, color: Colors.white)),
                barRadius: const Radius.circular(10),
                progressColor: Colors.deepPurpleAccent,
                backgroundColor: Colors.grey[800],
                animation: true,
                animateFromLastPercent: true,
              ),
            ),

            const Padding(
              padding: EdgeInsets.only(top: 20, left: 20),
              child: Align(alignment: Alignment.centerLeft, child: Text("> SYSTEM LOG", style: TextStyle(color: Colors.grey, fontSize: 10, letterSpacing: 2))),
            ),
            Expanded(
              child: Container(
                width: double.infinity,
                margin: const EdgeInsets.all(10),
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: Colors.black,
                  border: Border.all(color: Colors.white24),
                  borderRadius: BorderRadius.circular(5),
                ),
                child: ListView.builder(
                  controller: _terminalScroll,
                  itemCount: _logs.length,
                  itemBuilder: (ctx, i) => Text(
                    _logs[i], 
                    style: const TextStyle(color: Colors.greenAccent, fontFamily: 'monospace', fontSize: 11)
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