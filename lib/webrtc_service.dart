import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:cloud_firestore/cloud_firestore.dart';

const _roomsCollection = 'rooms';

// Define a typedef for the onTrack callback
typedef void OnTrackCallback(RTCTrackEvent event);

class WebRTCService {
  final FirebaseFirestore _firestore = FirebaseFirestore.instance;
  RTCPeerConnection? _peerConnection;
  RTCDataChannel? _dataChannel;
  final String _roomId;
  Map<String, dynamic>? _fileMetadata;
  List<Uint8List> _receivedChunks = [];
  int _receivedBytes = 0;


  // Stream controller to notify the UI about connection state changes
  final StreamController<RTCPeerConnectionState> _connectionStateController =
      StreamController.broadcast();
  Stream<RTCPeerConnectionState> get connectionStateStream =>
      _connectionStateController.stream;

  // Stream controller for file transfer progress
  final StreamController<double> _fileTransferProgressController =
      StreamController.broadcast();
  Stream<double> get fileTransferProgressStream =>
      _fileTransferProgressController.stream;
      
  // Stun servers
  final Map<String, dynamic> _iceServers = {
    'iceServers': [
      {'urls': 'stun:stun.l.google.com:19302'},
      {'urls': 'stun:stun1.l.google.com:19302'},
      {'urls': 'stun:stun2.l.google.com:19302'},
      {'urls': 'stun:stun3.l.google.com:19302'},
      {'urls': 'stun:stun4.l.google.com:19302'},
    ]
  };

  WebRTCService(this._roomId);

  Future<void> initialize({OnTrackCallback? onTrack, required bool isCaller}) async {
    _peerConnection = await createPeerConnection(_iceServers);

    _peerConnection!.onIceCandidate = (RTCIceCandidate candidate) {
      final candidatesCollection =
          isCaller ? 'callerCandidates' : 'calleeCandidates';
      _firestore
          .collection(_roomsCollection)
          .doc(_roomId)
          .collection(candidatesCollection)
          .add(candidate.toMap());
    };

    _peerConnection!.onConnectionState = (RTCPeerConnectionState state) {
      _connectionStateController.add(state);
    };

    _peerConnection!.onTrack = (RTCTrackEvent event) {
      onTrack?.call(event);
    };

    _peerConnection!.onDataChannel = (RTCDataChannel channel) {
      _dataChannel = channel;
      _setupDataChannelListeners();
    };

    if (isCaller) {
      _dataChannel = await _peerConnection?.createDataChannel(
        'fileTransfer',
        RTCDataChannelInit()
          ..maxRetransmits = 30
          ..ordered = true,
      );
      _setupDataChannelListeners();
    }

    await _listenForSignaling(isCaller: isCaller);
  }
  
  void _setupDataChannelListeners() {
     _dataChannel?.onDataChannelState = (state) {
      print("Data Channel State: $state");
    };

    _dataChannel?.onMessage = (RTCDataChannelMessage message) {
      if (message.isBinary) {
        _handleFileChunk(message.binary);
      } else {
        _handleFileMetadata(message.text);
      }
    };
  }

  void _handleFileMetadata(String metadata) {
    _fileMetadata = jsonDecode(metadata);
    _receivedChunks = [];
    _receivedBytes = 0;
    _fileTransferProgressController.add(0.0);
    print("Receiving file: ${_fileMetadata!['name']}");
  }

  void _handleFileChunk(Uint8List chunk) {
    if (_fileMetadata == null) return;

    _receivedChunks.add(chunk);
    _receivedBytes += chunk.length;

    double progress = _receivedBytes / _fileMetadata!['size'];
    _fileTransferProgressController.add(progress);

    if (_receivedBytes == _fileMetadata!['size']) {
      print("File received successfully!");
      // In a real app, you would save the file here
      // For example: final fileBytes = Uint8List.fromList(_receivedChunks.expand((x) => x).toList());
      _fileMetadata = null;
    }
  }


  Future<void> sendFile(FilePickerResult result) async {
    final file = result.files.first;
    final fileName = file.name;
    final fileSize = file.bytes!.length;

    // 1. Send metadata
    _dataChannel?.send(RTCDataChannelMessage(
      jsonEncode({'name': fileName, 'size': fileSize}),
    ));

    // 2. Send file in chunks
    const chunkSize = 16384; // 16KB
    int offset = 0;
    while (offset < fileSize) {
      final end = (offset + chunkSize > fileSize) ? fileSize : offset + chunkSize;
      final chunk = file.bytes!.sublist(offset, end);
      await _dataChannel?.send(RTCDataChannelMessage.fromBinary(chunk));
      offset += chunkSize;

      // Update progress
      _fileTransferProgressController.add(offset / fileSize);
       // Small delay to prevent network buffer overflow
      await Future.delayed(Duration(milliseconds: 5));
    }
     _fileTransferProgressController.add(1.0);
  }

  Future<void> _listenForSignaling({required bool isCaller}) async {
    var roomRef = _firestore.collection(_roomsCollection).doc(_roomId);
    final candidatesCollection =
        isCaller ? 'calleeCandidates' : 'callerCandidates';

    roomRef.collection(candidatesCollection).snapshots().listen((snapshot) {
      snapshot.docChanges.forEach((change) {
        if (change.type == DocumentChangeType.added) {
          _peerConnection!.addCandidate(
            RTCIceCandidate(
              change.doc.data()!['candidate'],
              change.doc.data()!['sdpMid'],
              change.doc.data()!['sdpMLineIndex'],
            ),
          );
        }
      });
    });

    roomRef.snapshots().listen((snapshot) async {
      var data = snapshot.data();
      if (data != null) {
        if (!isCaller && data['offer'] != null && _peerConnection?.getRemoteDescription() == null) {
          var offer = RTCSessionDescription(
            data['offer']['sdp'],
            data['offer']['type'],
          );
          await _peerConnection?.setRemoteDescription(offer);
          await createAnswer();
        }
        
        if (isCaller && data['answer'] != null && _peerConnection?.getRemoteDescription() == null) {
          var answer = RTCSessionDescription(
            data['answer']['sdp'],
            data['answer']['type'],
          );
          await _peerConnection?.setRemoteDescription(answer);
        }
      }
    });
  }

  Future<void> createOffer() async {
    if (_peerConnection == null) return;
    
    var roomRef = _firestore.collection(_roomsCollection).doc(_roomId);
    var offer = await _peerConnection!.createOffer();
    await _peerConnection!.setLocalDescription(offer);

    var roomWithOffer = {'offer': offer.toMap()};
    await roomRef.set(roomWithOffer, SetOptions(merge: true));
  }

  Future<void> createAnswer() async {
    if (_peerConnection == null) return;

    var roomRef = _firestore.collection(_roomsCollection).doc(_roomId);
    var roomSnapshot = await roomRef.get();
    
    if (roomSnapshot.exists && roomSnapshot.data()?['offer'] != null) {
       if (_peerConnection?.getRemoteDescription() == null) {
        var offer = roomSnapshot.data()?['offer'];
        await _peerConnection?.setRemoteDescription(
          RTCSessionDescription(offer['sdp'], offer['type']),
        );
      }

      var answer = await _peerConnection!.createAnswer();
      await _peerConnection!.setLocalDescription(answer);

      await roomRef.update({'answer': answer.toMap()});
    }
  }

  void addTrack(MediaStreamTrack track, MediaStream stream) {
    _peerConnection?.addTrack(track, stream);
  }

  void dispose() {
    _connectionStateController.close();
    _fileTransferProgressController.close();
    _peerConnection?.dispose();
    _dataChannel?.close();
  }
}

