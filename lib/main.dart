import 'dart:async';
import 'dart:math';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:mt_file_sharing/webrtc_service.dart';
import 'firebase_options.dart'; // ไฟล์ที่ flutterfire สร้างขึ้น

const _roomsCollection = 'rooms';

void main() async {
  // ตรวจสอบให้แน่ใจว่า Flutter พร้อมใช้งานก่อนเริ่มแอป
  WidgetsFlutterBinding.ensureInitialized();
  // เริ่มต้นการเชื่อมต่อกับ Firebase
  await Firebase.initializeApp(
    options: DefaultFirebaseOptions.currentPlatform,
  );
  runApp(const MyApp());
}

class MyApp extends StatelessWidget {
  const MyApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'P2P File Sharing',
      theme: ThemeData(
        colorScheme: ColorScheme.fromSeed(seedColor: Colors.blue),
        useMaterial3: true,
      ),
      home: const HomePage(),
    );
  }
}

class HomePage extends StatefulWidget {
  const HomePage({super.key});

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  final _roomIdController = TextEditingController();
  final _firestore = FirebaseFirestore.instance;

  // Function to generate a random room ID
  String _generateRoomId() {
    var r = Random();
    const chars = 'abcdefghijklmnopqrstuvwxyz1234567890';
    return List.generate(6, (index) => chars[r.nextInt(chars.length)]).join();
  }

  void _createRoom() async {
    final roomId = _generateRoomId();
    await _firestore.collection(_roomsCollection).doc(roomId).set({
      'createdAt': FieldValue.serverTimestamp(),
    });
    setState(() {
      _roomIdController.text = roomId;
    });
    _navigateToRoom(roomId, isCaller: true);
  }

  void _joinRoom() {
    final id = _roomIdController.text.trim();
    if (id.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Please enter a Room ID')),
      );
      return;
    }

    _firestore.collection(_roomsCollection).doc(id).get().then((doc) {
      if (doc.exists) {
        _navigateToRoom(id, isCaller: false);
      } else {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Room not found')),
        );
      }
    });
  }
  
  void _navigateToRoom(String roomId, {required bool isCaller}) {
    Navigator.push(
      context,
      MaterialPageRoute(
          builder: (context) =>
              RoomPage(roomId: roomId, isCaller: isCaller)),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        backgroundColor: Theme.of(context).colorScheme.inversePrimary,
        title: const Text('P2P File Sharing'),
      ),
      body: Center(
        child: Padding(
          padding: const EdgeInsets.all(20.0),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              TextField(
                controller: _roomIdController,
                decoration: const InputDecoration(
                  border: OutlineInputBorder(),
                  labelText: 'Enter Room ID',
                ),
              ),
              const SizedBox(height: 20),
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                children: [
                  ElevatedButton(
                      onPressed: _createRoom, child: const Text('Create Room')),
                  ElevatedButton(
                      onPressed: _joinRoom,
                      child: const Text('Join Room')),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  @override
  void dispose() {
    _roomIdController.dispose();
    super.dispose();
  }
}

class RoomPage extends StatefulWidget {
  final String roomId;
  final bool isCaller;

  const RoomPage({super.key, required this.roomId, required this.isCaller});

  @override
  State<RoomPage> createState() => _RoomPageState();
}

class _RoomPageState extends State<RoomPage> {
  late final WebRTCService _webRTCService;
  final _localRenderer = RTCVideoRenderer();
  final _remoteRenderer = RTCVideoRenderer();
  String _status = 'Initializing...';
  double _fileTransferProgress = 0.0;
  late StreamSubscription _connectionStateSubscription;
  late StreamSubscription _fileTransferSubscription;


  @override
  void initState() {
    super.initState();
    _webRTCService = WebRTCService(widget.roomId);
    _initializeRenderers();
    _initializeWebRTC();
  }

  Future<void> _initializeRenderers() async {
    await _localRenderer.initialize();
    await _remoteRenderer.initialize();
  }

  Future<void> _initializeWebRTC() async {
    await _webRTCService.initialize(
      isCaller: widget.isCaller,
      onTrack: (event) {
        if (event.track.kind == 'video') {
          setState(() {
            _remoteRenderer.srcObject = event.streams[0];
          });
        }
      },
    );

    // Get local media
    final mediaStream = await navigator.mediaDevices.getUserMedia({
      'video': true,
      'audio': false, // Audio can be added later if needed
    });
    
    setState(() {
      _localRenderer.srcObject = mediaStream;
    });

    mediaStream.getTracks().forEach((track) {
      _webRTCService.addTrack(track, mediaStream);
    });

    if (widget.isCaller) {
      await _webRTCService.createOffer();
    }

    _connectionStateSubscription =
        _webRTCService.connectionStateStream.listen((state) {
      setState(() {
        _status = state.toString().split('.').last;
      });
    });

    _fileTransferSubscription = 
        _webRTCService.fileTransferProgressStream.listen((progress) {
      setState(() {
        _fileTransferProgress = progress;
      });
    });
  }

  Future<void> _pickAndSendFile() async {
    FilePickerResult? result = await FilePicker.platform.pickFiles(
      withData: true,
    );

    if (result != null) {
      _webRTCService.sendFile(result);
    }
  }

  @override
  void dispose() {
    _connectionStateSubscription.cancel();
    _fileTransferSubscription.cancel();
    _localRenderer.dispose();
    _remoteRenderer.dispose();
    _webRTCService.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Text('Room: ${widget.roomId}'),
        actions: [
          IconButton(
            icon: const Icon(Icons.send),
            onPressed: _pickAndSendFile,
            tooltip: 'Send File',
          )
        ],
      ),
      body: Padding(
        padding: const EdgeInsets.all(8.0),
        child: Column(
          children: [
            if (_fileTransferProgress > 0 && _fileTransferProgress < 1)
              LinearProgressIndicator(value: _fileTransferProgress),
            Expanded(
              child: Row(
                children: [
                  Expanded(
                    child: Column(
                      children: [
                        const Text("Local Video"),
                        Expanded(child: RTCVideoView(_localRenderer, mirror: true)),
                      ],
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Column(
                      children: [
                        const Text("Remote Video"),
                        Expanded(child: RTCVideoView(_remoteRenderer)),
                      ],
                    ),
                  ),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 12.0),
              child: Text('Status: $_status'),
            ),
          ],
        ),
      ),
    );
  }
}

