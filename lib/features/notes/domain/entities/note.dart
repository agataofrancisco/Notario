import 'package:equatable/equatable.dart';
import '../../../../core/config/app_timezone.dart';

/// Entidade de Nota
class Note extends Equatable {
  final String id;
  final String userId;
  final String titulo;
  final String conteudo;
  final DateTime? lembrete; // Quando o usuário quer ser lembrado
  final bool notificacaoEnviada;
  final DateTime criadoEm;
  final DateTime atualizadoEm;

  const Note({
    required this.id,
    required this.userId,
    required this.titulo,
    required this.conteudo,
    this.lembrete,
    this.notificacaoEnviada = false,
    required this.criadoEm,
    required this.atualizadoEm,
  });

  @override
  List<Object?> get props => [
        id,
        userId,
        titulo,
        conteudo,
        lembrete,
        notificacaoEnviada,
        criadoEm,
        atualizadoEm,
      ];

  Note copyWith({
    String? id,
    String? userId,
    String? titulo,
    String? conteudo,
    DateTime? lembrete,
    bool? notificacaoEnviada,
    DateTime? criadoEm,
    DateTime? atualizadoEm,
  }) {
    return Note(
      id: id ?? this.id,
      userId: userId ?? this.userId,
      titulo: titulo ?? this.titulo,
      conteudo: conteudo ?? this.conteudo,
      lembrete: lembrete ?? this.lembrete,
      notificacaoEnviada: notificacaoEnviada ?? this.notificacaoEnviada,
      criadoEm: criadoEm ?? this.criadoEm,
      atualizadoEm: atualizadoEm ?? this.atualizadoEm,
    );
  }

  Map<String, dynamic> toJson() {
    return {
      'id': id,
      'userId': userId,
      'titulo': titulo,
      'conteudo': conteudo,
      'lembrete': lembrete?.toIso8601String(),
      'notificacaoEnviada': notificacaoEnviada,
      'criadoEm': criadoEm.toIso8601String(),
      'atualizadoEm': atualizadoEm.toIso8601String(),
    };
  }

  factory Note.fromJson(Map<String, dynamic> json) {
    return Note(
      id: json['id'] as String,
      userId: json['userId'] as String,
      titulo: json['titulo'] as String,
      conteudo: json['conteudo'] as String,
      lembrete: json['lembrete'] != null
          ? DateTime.parse(json['lembrete'] as String)
          : null,
      notificacaoEnviada: json['notificacaoEnviada'] as bool? ?? false,
      criadoEm: DateTime.parse(json['criadoEm'] as String),
      atualizadoEm: DateTime.parse(json['atualizadoEm'] as String),
    );
  }

  /// Converte para Map usado pelo armazenamento SQLite.
  Map<String, dynamic> toMap() {
    return {
      'id': id,
      'user_id': userId,
      'titulo': titulo,
      'conteudo': conteudo,
      'data_lembrete': lembrete?.toUtc().toIso8601String(),
      'notificacao_enviada': notificacaoEnviada ? 1 : 0,
      'criado_em': criadoEm.toUtc().toIso8601String(),
      'atualizado_em': atualizadoEm.toUtc().toIso8601String(),
    };
  }

  /// Cria Note a partir de um registo SQLite ou do formato JSON legado.
  factory Note.fromMap(Map<String, dynamic> map) {
    return Note(
      id: map['id'] as String,
      userId: map['user_id'] ?? map['userId'] ?? '',
      titulo: map['titulo'] as String,
      conteudo: map['conteudo'] as String,
      lembrete: map['data_lembrete'] != null || map['lembrete'] != null
          ? AppTimeZone.parseStored((map['data_lembrete'] ?? map['lembrete']) as String)
          : null,
      notificacaoEnviada: (map['notificacao_enviada'] as int? ?? 0) == 1 ||
          (map['notificacaoEnviada'] == true),
      criadoEm: AppTimeZone.parseStored((map['criado_em'] ?? map['criadoEm']) as String),
      atualizadoEm: AppTimeZone.parseStored(
          (map['atualizado_em'] ?? map['atualizadoEm']) as String),
    );
  }
}
