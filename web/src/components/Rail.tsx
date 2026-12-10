import { useRef, useState } from "react";
import {
  ArrowLeftRight,
  Check,
  LogOut,
  MessageCircle,
  Settings,
  User,
  UserPlus,
  Users,
  type LucideIcon,
} from "lucide-react";
import { canAddAccount, MAX_ACCOUNTS, signedInAccounts, switchBlockedBy, type SignedInAccount } from "../accountSwitch";
import { displayName } from "../format";
import { snapshot, type Snapshot } from "../motion/fly";
import { Avatar } from "./Avatar";
import { BrandMark } from "./BrandMark";
import { ContextMenu, useMenuExit, type MenuAnchor, type MenuItem } from "./ContextMenu";

export type Tab = "chats" | "contacts" | "settings";

export const TABS: { id: Tab; label: string; Icon: LucideIcon }[] = [
  { id: "chats", label: "Chats", Icon: MessageCircle },
  { id: "contacts", label: "Contacts", Icon: Users },
  { id: "settings", label: "Settings", Icon: Settings },
];

type NavProps = {
  tab: Tab;
  onSelect: (tab: Tab) => void;
  requestCount: number;
  /** Unread messages across chats (muted ones only when the badge setting counts them). */
  unreadCount: number;
};

function Badge({ count, what }: { count: number; what: string }) {
  if (count <= 0) return null;
  return (
    <span className="rail-badge">
      {count > 99 ? "99+" : count}
      <span className="sr-only"> {what}</span>
    </span>
  );
}

function TabBadge({ id, requestCount, unreadCount }: { id: Tab } & Omit<NavProps, "tab" | "onSelect">) {
  if (id === "contacts") return <Badge count={requestCount} what="pending requests" />;
  if (id === "chats") return <Badge count={unreadCount} what="unread messages" />;
  return null;
}

type AccountAction = "profile" | "settings" | "logout";

function accountItems(username: string): MenuItem<AccountAction>[] {
  return [
    { id: "profile", label: "Profile", Icon: User, separatorBefore: true },
    { id: "settings", label: "Settings", Icon: Settings },
    // Only the open account: the others stay signed in, and the next one opens.
    { id: "logout", label: `Log out of @${username}`, Icon: LogOut, danger: true, separatorBefore: true },
  ];
}

/**
 * The account menu's accounts ("Desktop — Account menu · Accounts"): the other accounts signed in
 * on this browser, each opened with its own PIN, and Add account. A call keeps the open account
 * open; three accounts is the most.
 */
function AccountsSection({
  others,
  onSwitch,
  onAdd,
}: {
  others: SignedInAccount[];
  onSwitch: (userId: string, drained: Promise<Snapshot | null>) => void;
  onAdd: () => void;
}) {
  const exit = useMenuExit();
  const blocked = switchBlockedBy();
  const full = !canAddAccount();
  return (
    <>
      {others.map((account) => (
        <button
          key={account.userId}
          type="button"
          role="menuitem"
          className="ctx-menu-item acct-menu-row"
          aria-disabled={blocked ? true : undefined}
          aria-label={`Switch to @${account.username}${blocked ? `. ${blocked}` : ", with its PIN"}`}
          onPointerDown={(event) => {
            // Starts on press: the drain is under way before the finger lifts.
            if (event.button !== 0 || blocked) return;
            event.preventDefault();
            pick(account, event.currentTarget);
          }}
          onKeyDown={(event) => {
            if (event.key !== "Enter" && event.key !== " ") return;
            event.preventDefault();
            if (!blocked) pick(account, event.currentTarget);
          }}
        >
          <Avatar name={account.username} seed={account.userId} size="sm" />
          <span className="ctx-menu-who">
            <strong>{displayName(account.username)}</strong>
            <span>{blocked ?? `@${account.username} · PIN to switch`}</span>
          </span>
          {blocked ? null : <ArrowLeftRight size={16} className="acct-menu-switch" aria-hidden="true" />}
        </button>
      ))}
      <button
        type="button"
        role="menuitem"
        className="ctx-menu-item acct-menu-add"
        aria-disabled={full || blocked ? true : undefined}
        aria-describedby={full ? "acct-menu-full" : undefined}
        onClick={() => {
          if (full || blocked) return;
          exit.leave(onAdd);
        }}
      >
        <UserPlus size={16} aria-hidden="true" />
        Add account
      </button>
      {full ? (
        <p id="acct-menu-full" className="acct-menu-note">
          {MAX_ACCOUNTS} accounts is the most on one browser
        </p>
      ) : null}
    </>
  );

  function pick(account: SignedInAccount, row: HTMLElement) {
    const avatar = row.querySelector<HTMLElement>(".avatar");
    // The caller starts dimming the chats now; the avatar is pictured once the menu is in it.
    const drained = new Promise<Snapshot | null>((resolve) => {
      if (avatar) exit.drain(avatar, () => resolve(snapshot(avatar)));
      else exit.leave(() => resolve(null));
    });
    onSwitch(account.userId, drained);
  }
}

export function Rail({
  tab,
  onSelect,
  requestCount,
  unreadCount,
  user,
  onProfile,
  onLogout,
  onSwitchAccount,
  onAddAccount,
}: NavProps & {
  user: { id: string; username: string };
  /** Opens the profile sheet. */
  onProfile: () => void;
  /** Asks to log out (the caller confirms first). */
  onLogout: () => void;
  /** Opens another signed-in account. `drained` settles once the menu has shrunk into its avatar,
   * with a picture of that avatar where it is; the menu closes then. */
  onSwitchAccount: (userId: string, drained: Promise<Snapshot | null>) => void;
  /** Goes to Add account. */
  onAddAccount: () => void;
}) {
  const me = useRef<HTMLButtonElement>(null);
  /** Where the account menu opens: beside the avatar, bottom edges aligned. */
  const [accountMenu, setAccountMenu] = useState<MenuAnchor | null>(null);

  function toggleAccountMenu() {
    if (accountMenu) {
      setAccountMenu(null);
      return;
    }
    const rect = me.current?.getBoundingClientRect();
    if (!rect) return;
    // Its bottom-left corner sits over the avatar: the menu unfolds up and out of it.
    setAccountMenu({ x: rect.left - 8, y: rect.bottom + 8 });
  }

  function runAccountAction(action: AccountAction) {
    setAccountMenu(null);
    if (action === "profile") onProfile();
    else if (action === "settings") onSelect("settings");
    else onLogout();
  }

  return (
    <nav className="rail" aria-label="Main">
      <div className="rail-mark" aria-hidden="true">
        <BrandMark size={36} />
      </div>
      <div className="rail-tabs">
        {TABS.map(({ id, label, Icon }) => (
          <button
            key={id}
            type="button"
            className={tab === id ? "rail-btn active" : "rail-btn"}
            onClick={() => onSelect(id)}
            aria-label={label}
            aria-current={tab === id ? "page" : undefined}
            title={label}
          >
            <Icon size={20} />
            <TabBadge id={id} requestCount={requestCount} unreadCount={unreadCount} />
          </button>
        ))}
      </div>
      <button
        ref={me}
        type="button"
        className="rail-me"
        onClick={toggleAccountMenu}
        aria-label={`Account — ${user.username}`}
        aria-haspopup="menu"
        aria-expanded={accountMenu !== null}
        title={user.username}
      >
        <Avatar name={user.username} seed={user.id} size="sm" />
      </button>
      {accountMenu ? (
        <ContextMenu
          anchor={accountMenu}
          items={accountItems(user.username)}
          label="Account"
          className="acct-menu"
          header={
            <div className="acct-menu-head">
              <span className="acct-menu-label">Accounts on this browser</span>
              <span className="acct-menu-open">
                <Avatar name={displayName(user.username)} seed={user.id} size="sm" />
                <span className="ctx-menu-who">
                  <strong>{displayName(user.username)}</strong>
                  <span>@{user.username} · open</span>
                </span>
                <Check size={16} className="acct-menu-check" aria-hidden="true" />
              </span>
            </div>
          }
          section={
            <AccountsSection
              others={signedInAccounts().filter((account) => !account.open)}
              onSwitch={(userId, drained) => {
                onSwitchAccount(userId, drained);
                void drained.then(() => setAccountMenu(null));
              }}
              onAdd={() => {
                setAccountMenu(null);
                onAddAccount();
              }}
            />
          }
          onSelect={runAccountAction}
          onClose={() => setAccountMenu(null)}
          trigger={me.current}
          morphFrom={me.current}
          sharedAvatar={me.current?.querySelector<HTMLElement>(".avatar") ?? null}
        />
      ) : null}
    </nav>
  );
}

export function TabBar({ tab, onSelect, requestCount, unreadCount }: NavProps) {
  return (
    <nav className="tab-bar" aria-label="Sections">
      {TABS.map(({ id, label, Icon }) => (
        <button
          key={id}
          type="button"
          className={tab === id ? "tab active" : "tab"}
          onClick={() => onSelect(id)}
          aria-current={tab === id ? "page" : undefined}
        >
          <span className="tab-icon">
            <Icon size={21} />
            <TabBadge id={id} requestCount={requestCount} unreadCount={unreadCount} />
          </span>
          {label}
        </button>
      ))}
    </nav>
  );
}
