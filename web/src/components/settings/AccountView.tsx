import { useEffect, useState } from "react";
import {
  AtSign,
  Check,
  ChevronRight,
  Hash,
  Key,
  Link2,
  LogOut,
  QrCode,
  RotateCcw,
  ShieldCheck,
  Trash2,
  UserPlus,
} from "lucide-react";
import {
  MAX_ACCOUNTS,
  onAccountsChanged,
  signedInAccounts,
  switchBlockedBy,
  type SignedInAccount,
} from "../../accountSwitch";
import { api, ApiError, type Session } from "../../api/client";
import { displayName } from "../../format";
import { snapshot, type Snapshot } from "../../motion/fly";
import { saveShareCode } from "../../session";
import { Avatar } from "../Avatar";
import { CopyButton } from "../CopyButton";
import { ConfirmDialog } from "./ConfirmDialog";
import { DELETE_ACCOUNT_COPY } from "./deleteAccount";
import { SettingsGroup, SettingsNote, SettingsRow } from "./SettingsRow";

/**
 * Account: your profile card (a band, the avatar over its edge, the QR code and invite link as
 * two round buttons), the other accounts signed in on this browser, then what identifies you,
 * how people add you (share code, invite link, QR code and its reset), and the two ways out —
 * logging this browser out, or deleting the account.
 */
export function AccountView({
  session,
  shareLink,
  onShowQr,
  onShareCodeChanged,
  onLogout,
  onDeleteAccount,
  onUnauthorized,
  onSwitchAccount,
  onAddAccount,
}: {
  session: Session;
  shareLink: string;
  onShowQr: () => void;
  /** Opens another signed-in account (its PIN comes next); `drained` gives its avatar's picture. */
  onSwitchAccount: (userId: string, drained: Promise<Snapshot | null>) => void;
  /** Goes to Add account. */
  onAddAccount: () => void;
  onShareCodeChanged: (shareCode: string) => void;
  onLogout: () => void;
  onDeleteAccount: () => void;
  onUnauthorized: (err?: unknown) => void;
}) {
  const name = displayName(session.user.username);
  const handle = `@${session.user.username}`;
  const [confirmingReset, setConfirmingReset] = useState(false);
  const [resetting, setResetting] = useState(false);
  const [notice, setNotice] = useState<string | null>(null);
  const [error, setError] = useState<string | null>(null);
  const [copiedLink, setCopiedLink] = useState(false);
  // Re-read when an account signs in or out elsewhere (another tab, a 14-day expiry).
  const [accounts, setAccounts] = useState(() => signedInAccounts());
  useEffect(() => onAccountsChanged(() => setAccounts(signedInAccounts())), []);
  const others = accounts.filter((account) => !account.open);
  const blocked = switchBlockedBy();
  const full = accounts.length >= MAX_ACCOUNTS;

  function switchTo(account: SignedInAccount, row: HTMLElement) {
    if (blocked) return;
    const avatar = row.querySelector<HTMLElement>(".avatar");
    onSwitchAccount(account.userId, Promise.resolve(avatar ? snapshot(avatar) : null));
  }

  useEffect(() => {
    if (!confirmingReset) return;
    const onKeyDown = (event: KeyboardEvent) => {
      if (event.key === "Escape") setConfirmingReset(false);
    };
    document.addEventListener("keydown", onKeyDown);
    return () => document.removeEventListener("keydown", onKeyDown);
  }, [confirmingReset]);

  useEffect(() => {
    if (!copiedLink) return;
    const timer = window.setTimeout(() => setCopiedLink(false), 1600);
    return () => window.clearTimeout(timer);
  }, [copiedLink]);

  async function copyLink() {
    try {
      await navigator.clipboard.writeText(shareLink);
      setCopiedLink(true);
    } catch {
      /* clipboard blocked: the link stays selectable in the row below */
    }
  }

  async function resetShareCode() {
    setConfirmingReset(false);
    setResetting(true);
    setError(null);
    setNotice(null);
    try {
      const { share_code: shareCode } = await api.rotateShareCode(session.token);
      saveShareCode(shareCode);
      onShareCodeChanged(shareCode);
      setNotice("New QR code ready. The old one no longer works.");
    } catch (err) {
      if (err instanceof ApiError && err.isAuthFailure) {
        onUnauthorized(err);
        return;
      }
      setError(err instanceof ApiError ? err.message : "Could not reset your QR code.");
    } finally {
      setResetting(false);
    }
  }

  return (
    <>
      <div className="set-card set-profile">
        <span className="set-profile-band" aria-hidden="true" />
        <span className="set-profile-avatar">
          <Avatar name={name} seed={session.user.id} size="lg" />
        </span>
        <div className="set-profile-actions">
          <button type="button" className="set-profile-btn" onClick={onShowQr} aria-label="Show QR code" title="Show QR code">
            <QrCode size={18} aria-hidden="true" />
          </button>
          <button
            type="button"
            className="set-profile-btn"
            onClick={() => void copyLink()}
            aria-label="Copy invite link"
            title={copiedLink ? "Link copied" : "Copy invite link"}
          >
            {copiedLink ? <Check size={18} aria-hidden="true" /> : <Link2 size={18} aria-hidden="true" />}
          </button>
        </div>
        <div className="set-profile-who">
          <strong>{name}</strong>
          <span>{handle}</span>
          <span className="set-profile-e2e">
            <ShieldCheck size={14} aria-hidden="true" />
            End-to-end encrypted on every device
          </span>
        </div>
        <span className="sr-only" aria-live="polite">
          {copiedLink ? "Invite link copied" : ""}
        </span>
      </div>

      <SettingsGroup title="Other accounts">
        {others.map((account) => (
          <button
            key={account.userId}
            type="button"
            className="set-row set-row-button set-acct-row"
            aria-disabled={blocked ? true : undefined}
            aria-label={`Switch to @${account.username}${blocked ? `. ${blocked}` : ", with its PIN"}`}
            onClick={(event) => switchTo(account, event.currentTarget)}
          >
            <Avatar name={account.username} seed={account.userId} size="sm" />
            <span className="set-row-copy">
              <strong>{displayName(account.username)}</strong>
              <span>{blocked ?? `@${account.username} · PIN to switch`}</span>
            </span>
            <ChevronRight size={16} className="set-chevron" aria-hidden="true" />
          </button>
        ))}
        <button
          type="button"
          className="set-row set-row-button set-acct-add"
          aria-disabled={full || blocked ? true : undefined}
          onClick={() => {
            if (!full && !blocked) onAddAccount();
          }}
        >
          <span className="set-ico" aria-hidden="true">
            <UserPlus size={20} />
          </span>
          <span className="set-row-copy">
            <strong>Add account</strong>
            {full ? <span>{MAX_ACCOUNTS} accounts is the most on one browser</span> : null}
          </span>
          <ChevronRight size={16} className="set-chevron" aria-hidden="true" />
        </button>
      </SettingsGroup>
      <SettingsNote>
        Each account opens with its own PIN. Switching locks {handle}’s chats until you come back. Up to{" "}
        {MAX_ACCOUNTS} accounts on one browser.
      </SettingsNote>

      <SettingsGroup title="Identity">
        <SettingsRow title="Username" Icon={AtSign} value={handle} />
        <div className="set-row">
          <span className="set-ico" aria-hidden="true">
            <Hash size={20} />
          </span>
          <span className="set-row-copy">
            <strong>Account ID</strong>
            <code>{session.user.id}</code>
          </span>
          <CopyButton value={session.user.id} label="account ID" />
        </div>
      </SettingsGroup>
      <SettingsNote>
        Your username is shared only with people you have both added. The server never sees it.
      </SettingsNote>

      <SettingsGroup title="How people add you">
        <div className="set-row">
          <span className="set-ico" aria-hidden="true">
            <Key size={20} />
          </span>
          <span className="set-row-copy">
            <strong>Share code</strong>
            <code>{session.user.share_code}</code>
          </span>
          <CopyButton value={session.user.share_code} label="share code" />
        </div>
        <div className="set-row">
          <span className="set-ico" aria-hidden="true">
            <Link2 size={20} />
          </span>
          <span className="set-row-copy">
            <strong>Invite link</strong>
            <code>{shareLink}</code>
          </span>
          <CopyButton value={shareLink} label="invite link" />
        </div>
        <SettingsRow
          title={resetting ? "Resetting…" : "Reset QR code"}
          subtitle="A new QR code, share code and invite link. The old ones stop working."
          Icon={RotateCcw}
          wrapSubtitle
          disabled={resetting}
          onClick={() => setConfirmingReset(true)}
        />
      </SettingsGroup>
      <SettingsNote>
        {notice ??
          "The QR code, share code and link open the same door: anyone holding one can send you a contact request. Existing contacts keep working after a reset."}
      </SettingsNote>

      <SettingsGroup title="Leaving">
        <SettingsRow
          title="Log out"
          subtitle="Erases the keys and messages on this browser. Your account and other devices stay."
          Icon={LogOut}
          wrapSubtitle
          onClick={onLogout}
        />
        <SettingsRow
          title={DELETE_ACCOUNT_COPY.rowTitle}
          subtitle={DELETE_ACCOUNT_COPY.rowSubtitle}
          Icon={Trash2}
          danger
          wrapSubtitle
          onClick={onDeleteAccount}
        />
      </SettingsGroup>

      {error ? <p className="set-error">{error}</p> : null}

      {confirmingReset ? (
        <ConfirmDialog
          title="Reset your QR code?"
          body="Your current QR code, share code and invite link stop working. Anyone who wants to add you will need the new one. Your contacts aren't affected."
          action="Reset"
          onCancel={() => setConfirmingReset(false)}
          onConfirm={() => void resetShareCode()}
        />
      ) : null}
    </>
  );
}
