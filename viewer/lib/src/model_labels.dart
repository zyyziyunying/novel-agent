String roleLabel(String role) => switch (role) {
  'plan' => '规划推演',
  'selection' => '选材',
  'write' => '正文起草',
  'edit' => '选段改写',
  'continuity' => '一致性审查',
  'style' => '文笔审查',
  'memory' => '逐章记忆',
  'impactAdvice' => '影响建议',
  'summary' => '分层摘要',
  'blurb' => '作品简介',
  'document' => '资料简介',
  'discussion' => '讨论',
  'review' => '审查提案',
  _ => role,
};

String thinkingLabel(String mode) => switch (mode) {
  'off' => '关闭',
  'low' => '低',
  'high' => '高',
  'max' => '最高',
  _ => mode,
};

String sourceLabel(String layer) => switch (layer) {
  'baseline' => '兼容默认',
  'workspace' => '工作区',
  'work' => '本作品',
  'task' => '仅本次',
  _ => layer,
};

String fieldLabel(String field) => switch (field) {
  'provider' => '供应商',
  'model' => '模型',
  'thinking' => '思考模式',
  'temperature' => '温度',
  'topP' => 'Top P',
  'maxOutputTokens' => '输出上限',
  'inputLimitUnits' => '输入上限',
  'timeoutMs' => '请求超时',
  _ => field,
};
