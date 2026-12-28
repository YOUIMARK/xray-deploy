; 删除、替换和恢复以单个片段路径为单位建模。运行 z3 tests/config-invariants.smt2
; 预期依次为 unsat、unsat、unsat、sat、unsat、sat。模型假设锁内无外部改写，撤销操作成功。
(set-logic QF_LIA)
; 0 表示路径不存在，正数表示文件内容的身份。old 和 target 可任意相同或不同。
(declare-const old Int)
(declare-const target Int)
(assert (and (>= old 0) (>= target 0)))
(define-fun keep () Bool (and (> old 0) (= old target)))
(define-fun incoming () Bool (and (> target 0) (not keep)))
(define-fun stale () Bool (and (> old 0) (not incoming) (not keep)))
(define-fun published () Int (ite incoming target (ite stale 0 old)))
(push)
; 发布完成后，任意路径都与目标一致。
(assert (not (= published target)))
(check-sat)
(pop)
(push)
; 任意中断点。被替换的原件有硬链接，删除的原件被移动，新增文件没有原件。
(declare-const applied Bool)
(assert (=> applied (or incoming stale)))
(define-fun live () Int (ite applied published old))
(define-fun saved () Int (ite (or (and incoming (> old 0)) (and applied stale)) old 0))
(define-fun restored () Int (ite applied (ite (> saved 0) saved 0) live))
(assert (not (= restored old)))
(check-sat)
(pop)
(push)
; 备份轮换。旧目录位于 last 或 .old。第一次重命名后，.old 仍须可读。
(declare-const last Int)
(declare-const fallback Int)
(assert (and (>= last 0) (>= fallback 0) (or (> last 0) (> fallback 0))))
(define-fun chosen () Int (ite (> last 0) last fallback))
(define-fun after-clean () Int (ite (> last 0) 0 fallback))
(define-fun after-move () Int (ite (> last 0) last after-clean))
(push)
(assert (not (= chosen after-move)))
(check-sat)
(pop)
; 旧实现无条件清除 .old。仅有 .old 且新备份发布失败时存在丢失反例。
(assert (and (= last 0) (> fallback 0) (not (= chosen last))))
(check-sat)
(pop)

; 旧版 prepared 账本按 JSON 副本恢复。收尾时，清快照可能只删掉其中一个就中断。
; 新版直接移回原目录，不重放片段副本。
; cut 表示中断前开始的操作数。撤销 prepared 账本后才允许开始清快照。
(declare-const cut Int)
(declare-const removed Bool)
(assert (and (<= 0 cut) (<= cut 2)))
(define-fun survives-retry ((retire Int) (cleanup Int)) Bool
    (let ((replay (< cut retire))
          (in-snapshot (not (and (>= cut cleanup) removed))))
        (ite replay in-snapshot true)))
(push)
; 新顺序下已恢复的片段不会因重试消失。
(assert (not (survives-retry 1 2)))
(check-sat)
(pop)
; 旧顺序反例为 cut=1、removed=true，此时仍有 prepared 账本。
(assert (not (survives-retry 2 1)))
(check-sat)
