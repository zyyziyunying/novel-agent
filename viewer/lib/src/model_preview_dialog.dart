import 'package:flutter/material.dart';
import 'package:novel_contracts/novel_contracts.dart';
import 'library_gateway.dart';
import 'model_settings_dialog.dart';

Future<GenerationSettings?> showModelPreview(
  BuildContext context,
  ScopedGateway gateway, {
  required String kind,
  String? work,
  String? title,
  List<String> reviews = const [],
  String? note,
  GenerationSettings? initial,
}) => showDialog<GenerationSettings>(
  context: context,
  barrierDismissible: false,
  builder: (_) => ModelOptionsDialog(
    gateway: gateway,
    work: work,
    title: title,
    kind: kind,
    reviews: reviews,
    note: note,
    initial: initial,
  ),
);
