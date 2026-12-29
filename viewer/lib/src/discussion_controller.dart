part of 'library_controller.dart';

class DiscussionRequestState {
  bool busy = false;
  String? error;
  LibraryCommand? pending;
  GenerationSettings? nextSettings;
}

String discussionFailure(String? code) => switch (code) {
  'model_unavailable' => '未配置模型，记录可查看，成果仍可保存到知识库。',
  'model_failed' => '模型调用失败或回复无效，请重试本轮。',
  'input_budget' => '本轮输入或补读超过预算，请缩小范围或另开讨论。',
  'invalid_selection' => '模型选择了未授权或重复的来源，本轮未生成。',
  'visibility_conflict' => '本轮输入含暂不披露的信息，请调整范围或采用资料。',
  'request_conflict' => '任务输入已固定，请重新发起讨论。',
  'interrupted' => '本轮已中断，请重试本轮以继续原请求。',
  'version_conflict' => '正文或资料来源已变化，回复未采用。请发起新一轮讨论。',
  _ => '结果尚未确认，请刷新或用原请求重试。',
};

extension DiscussionActions on LibraryController {
  DiscussionRequestState discussionState(String workId, String discussionId) =>
      discussionRequests.putIfAbsent((
        workId,
        discussionId,
      ), DiscussionRequestState.new);

  Discussion? selectedDiscussion(String workId) {
    final discussions = workspace!.work(workId).discussions;
    return discussions
            .where((d) => d.id == selectedDiscussions[workId])
            .firstOrNull ??
        discussions.firstOrNull;
  }

  void selectDiscussion(String workId, String id) {
    selectedDiscussions[workId] = id;
    _changed();
  }

  Future<bool> createDiscussion(
    String workId,
    String id,
    String title,
    String? chapterId,
  ) => _catalog('createDiscussion', CommandTarget.work(workId), {
    'id': id,
    'title': title,
    'chapterId': chapterId,
  });

  Future<bool> adoptDiscussionKnowledge({
    required DiscussionSource source,
    required String libraryId,
    required String documentId,
    required KnowledgeVersion version,
  }) => _catalog(
    'adoptDiscussionMessage',
    CommandTarget.library(libraryId, workId: version.associatedWorkId),
    {
      'source': source.toJson(),
      'documentId': documentId,
      'expectedVersionId': null,
      'version': version.toJson(),
    },
  );

  Future<bool> adoptDiscussionEdit(
    DiscussionSource source,
    WorkProposal proposal,
  ) => _catalog('adoptDiscussionMessage', CommandTarget.work(source.workId), {
    'source': source.toJson(),
    'proposal': proposal.toJson(),
  });

  Future<bool> sendDiscussion(String workId, String discussionId, String body) {
    final command = LibraryCommand(
      requestId: '$_session-${++_sequence}',
      expectedRevision: workspace!.revision,
      target: CommandTarget.discussion(
        workId: workId,
        discussionId: discussionId,
      ),
      operation: 'sendDiscussionMessage',
      modelSettings: discussionState(workId, discussionId).nextSettings,
      payload: {'messageId': newKnowledgeId('message'), 'body': body},
    );
    return _runDiscussion(command, newTurn: true);
  }

  Future<bool> retryDiscussion(
    String workId,
    String discussionId,
    String requestId,
  ) {
    final state = discussionState(workId, discussionId);
    if (state.pending != null) return _runDiscussion(state.pending!);
    final discussion = workspace!
        .work(workId)
        .discussions
        .firstWhere((d) => d.id == discussionId);
    final turn = discussion.turns.firstWhere((t) => t.requestId == requestId);
    final author = discussion.messages.firstWhere(
      (m) => m.id == turn.authorMessageId,
    );
    return _runDiscussion(
      LibraryCommand(
        requestId: turn.requestId,
        expectedRevision: turn.basis.revision,
        target: CommandTarget.discussion(
          workId: workId,
          discussionId: discussionId,
        ),
        operation: 'sendDiscussionMessage',
        payload: {'messageId': author.id, 'body': author.body},
      ),
    );
  }

  DiscussionTurn? _discussionTurn(LibraryCommand command) => workspace?.works
      .where((w) => w.id == command.target.workId)
      .firstOrNull
      ?.discussions
      .where((d) => d.id == command.target.discussionId)
      .firstOrNull
      ?.turns
      .where((t) => t.requestId == command.requestId)
      .firstOrNull;

  Future<bool> _runDiscussion(
    LibraryCommand command, {
    bool newTurn = false,
  }) async {
    final state = discussionState(
      command.target.workId!,
      command.target.discussionId!,
    );
    if (_disposed ||
        state.busy ||
        busy ||
        (hasPending && state.pending?.requestId != command.requestId)) {
      return false;
    }
    state.busy = true;
    state.error = null;
    _changed();
    try {
      if (!newTurn && state.pending == null && gateway is ScopedGateway) {
        final original = await (gateway as ScopedGateway).modelRequest(
          command.target.workId!,
          command.requestId,
        );
        if (original != null) {
          final stored = LibraryCommand.fromV3(original);
          if (stored.operation != command.operation ||
              stored.requestId != command.requestId ||
              stored.target.workId != command.target.workId ||
              stored.target.discussionId != command.target.discussionId ||
              stored.payload['body'] != command.payload['body'] ||
              stored.payload['messageId'] != command.payload['messageId']) {
            throw const GatewayFailure('本轮身份不一致，请先刷新。');
          }
          command = stored;
        }
      }
      _apply(await gateway.execute(command));
      final turn = _discussionTurn(command);
      state.pending = turn?.status == 'pending' ? command : null;
      if (turn?.status == 'completed') return true;
      state.error = discussionFailure(turn?.errorCode);
    } on GatewayFailure catch (failure) {
      final turn = _discussionTurn(command);
      if (turn?.status == 'completed') {
        state.pending = null;
        return true;
      }
      state.pending =
          failure.uncertain && (turn == null || turn.status == 'pending')
          ? command
          : null;
      state.error = turn?.status == 'failed'
          ? discussionFailure(turn!.errorCode)
          : failure.message;
    } on Object {
      state.pending = command;
      state.error = '结果尚未确认，请刷新或重试本轮。';
    } finally {
      if (newTurn &&
          (_discussionTurn(command) != null || state.pending != null)) {
        state.nextSettings = null;
      }
      state.busy = false;
      _changed();
    }
    return false;
  }
}
