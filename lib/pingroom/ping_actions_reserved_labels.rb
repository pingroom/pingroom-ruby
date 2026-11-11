# frozen_string_literal: true

module PingRoom
  module PingActions
    # PingRoom's own notification buttons in their comparison form (see
    # PingActions.comparison_form): every shipped translation of Pong back, Mute
    # room, Confirm and the claim buttons, plus the bare words. A label equal to
    # one of these is refused. Equal, in order, to `reserved_labels` in
    # docs/contracts/ping-actions.json (test/contracts/ping-actions.json here);
    # test/contract_ping_actions_test.rb fails when they differ. To refresh it,
    # replace the list below with the fixture's `reserved_labels`, in order.
    RESERVED_LABELS = [
      'abbrechen', 'abgeben', 'ack', 'acknowledge',
      'annuler', 'annulla', 'balasdenganpong', 'batal',
      'benhallederim', 'bestätigen', 'bırak', 'cancel',
      'cancelar', 'cipensoio', 'completato', 'concluir',
      'concluído', 'conferma', 'confirm', 'confirmar',
      'confirmer', 'couperlesondusalon', 'dejarlo', 'devolverpong',
      'done', 'erledigt', 'euassumo', 'eucuidodisso',
      'fatto', 'fertig', 'ichübernehme', 'illtakeit',
      'i̇ptal', 'jemenoccupe', 'laisser', 'lascia',
      'lepaskan', 'letgo', 'liberar', 'listo',
      'meencargoyo', 'meneoccupoio', 'mute', 'muteroom',
      'odayısessizeal', 'onayla', 'pingroom', 'pong',
      'pongback', 'ponggönder', 'pongzurück', 'pongभेजें',
      'pongを返す', 'raumstummschalten', 'renvoyerunpong', 'respondercompong',
      'rispondiconpong', 'sahkan', 'sayaambil', 'sayauruskan',
      'selesai', 'senyapkanbilik', 'silenciarsala', 'silenziastanza',
      'soltar', 'tamamla', 'tamamlandı', 'terminé',
      'unmute', 'беру', 'готово', 'ответитьpong',
      'отказаться', 'отключитьзвуккомнаты', 'отмена', 'отменить',
      'подтвердить', 'явозьмусь', 'أتخلىعنه', 'إلغاء',
      'انجامشد', 'بیصداکردناتاق', 'تأكيد', 'تأیید',
      'تخلَّعنه', 'تم', 'ردبـpong', 'رهاکردن',
      'سأتولىالأمر', 'كتمالغرفة', 'لغو', 'منانجامشمیدهم',
      'پاسخباpong', 'छोड़दें', 'छोड़ें', 'पुष्टिकरें',
      'पूराहुआ', 'मैंइसेलेलूँ', 'मैंसंभालूँगा', 'रद्दकरें',
      'रूमम्यूटकरें', 'キャンセル', 'ルームをミュート', '取消',
      '回复pong', '完了', '完成', '将房间静音',
      '已完成', '引き受ける', '我來處理', '我来',
      '我来处理', '手放す', '放弃', '放棄',
      '确认', '確認'
    ].freeze
  end
end
