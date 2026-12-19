// #734. The panel button shows the icon + active account's name + session % (recommended % when unknown).
// Opening the menu runs `node model.mjs` (local file read only). The two buttons run
// `node refresh.mjs usage|billing`, which call the installed claudestatus code.
import Gio from 'gi://Gio';
import GLib from 'gi://GLib';
import GObject from 'gi://GObject';
import St from 'gi://St';
import Clutter from 'gi://Clutter';
import {Extension} from 'resource:///org/gnome/shell/extensions/extension.js';
import * as Main from 'resource:///org/gnome/shell/ui/main.js';
import * as PanelMenu from 'resource:///org/gnome/shell/ui/panelMenu.js';
import * as PopupMenu from 'resource:///org/gnome/shell/ui/popupMenu.js';
import * as ModalDialog from 'resource:///org/gnome/shell/ui/modalDialog.js';
import {NODE_NOT_FOUND, resolveNodeBin} from './node_resolve.js';

// install_claudestatus_bar copies model.mjs, refresh.mjs and labels.mjs here (not beside the extension,
// which is copied to ~/.local/share/gnome-shell/extensions/).
const HELPER_DIR = `${GLib.get_user_data_dir()}/claudestatus-bar/claudestatus_bar`;

// GLib-backed io for resolveNodeBin (#1238): missing files and dirs read as null / [].
const nodeIo = {
    which: name => GLib.find_program_in_path(name),
    readText: path => {
        try {
            const [ok, bytes] = GLib.file_get_contents(path);
            return ok ? new TextDecoder().decode(bytes) : null;
        } catch {
            return null;
        }
    },
    listDir: path => {
        const names = [];
        try {
            const dir = GLib.Dir.open(path, 0);
            for (let n = dir.read_name(); n !== null; n = dir.read_name())
                names.push(n);
            dir.close();
        } catch {
            // missing dir: no versions
        }
        return names;
    },
    isExecutable: path => GLib.file_test(path, GLib.FileTest.IS_EXECUTABLE),
};

// Resolved on every call, so a node installed after the shell started is picked up.
function findNode() {
    const home = GLib.get_home_dir();
    return resolveNodeBin(home, GLib.getenv('NVM_DIR') || `${home}/.nvm`, nodeIo);
}

// done(stdout) on success; done(null, message) when node cannot run or exits non-zero;
// done(null, NODE_NOT_FOUND) when no node binary exists at all.
function node(helperPath, script, args, done) {
    const nodeBin = findNode();
    if (!nodeBin) {
        done(null, NODE_NOT_FOUND);
        return;
    }
    const proc = Gio.Subprocess.new(
        [nodeBin, `${helperPath}/${script}`, ...args],
        Gio.SubprocessFlags.STDOUT_PIPE | Gio.SubprocessFlags.STDERR_PIPE);
    proc.communicate_utf8_async(null, null, (p, res) => {
        try {
            const [, out, err] = p.communicate_utf8_finish(res);
            if (p.get_successful())
                done(out);
            else
                done(null, (err || '').trim().split('\n').pop() || `exit ${p.get_exit_status()}`);
        } catch (e) {
            logError(e, 'claudestatus-bar');
            done(null, e.message);
        }
    });
}

const Indicator = GObject.registerClass(
class Indicator extends PanelMenu.Button {
    _init(helperPath, iconPath) {
        super._init(0.0, 'claudestatus bar');
        this._dir = helperPath;
        const box = new St.BoxLayout({style_class: 'panel-status-menu-box'});
        box.add_child(new St.Icon({gicon: Gio.icon_new_for_string(iconPath), style_class: 'system-status-icon'}));
        this._label = new St.Label({text: '—', y_align: Clutter.ActorAlign.CENTER});
        box.add_child(this._label);
        this.add_child(box);

        this._blocks = new PopupMenu.PopupMenuSection();
        this.menu.addMenuItem(this._blocks);
        this.menu.addMenuItem(new PopupMenu.PopupSeparatorMenuItem());
        this._addButton('Refresh usage', 'usage');
        this._addButton('Refresh billing', 'billing');
        this._addItem = new PopupMenu.PopupMenuItem('+ Add account');
        this._addItem.connect('activate', () => this._addAccountDialog());
        this.menu.addMenuItem(this._addItem);

        this.menu.connect('open-state-changed', (_m, open) => open && this._reload());
        this._reload();
    }

    _addButton(title, kind) {
        const item = new PopupMenu.PopupMenuItem(title);
        item.connect('activate', () => {
            this._label.text = '…';
            node(this._dir, 'refresh.mjs', [kind], (_out, err) => {
                if (this._destroyed)
                    return;
                this._reload(err ? `Refresh ${kind} failed: ${err}` : null);
            });
        });
        this.menu.addMenuItem(item);
    }

    // Name (required). The dialog only collects it; _runAdd does the login.
    _addAccountDialog() {
        this.menu.close();
        const dialog = new ModalDialog.ModalDialog({styleClass: 'prompt-dialog'});
        this._dialog = dialog;
        dialog.connect('closed', () => {
            if (this._dialog === dialog)
                this._dialog = null;
            dialog.destroy();
        });
        const box = new St.BoxLayout({vertical: true, style: 'spacing: 8px;'});
        const nameEntry = new St.Entry({hint_text: 'Account name', can_focus: true});
        const status = new St.Label({text: ''});
        [new St.Label({text: 'Add Claude account'}), nameEntry, status]
            .forEach(w => box.add_child(w));
        dialog.contentLayout.add_child(box);
        dialog.addButton({label: 'Cancel', key: Clutter.KEY_Escape, action: () => dialog.close()});
        dialog.addButton({
            label: 'Add and log in',
            default: true,
            action: () => {
                const name = nameEntry.text.trim();
                if (!name || name.includes('/')) {
                    status.text = name ? "Name must not contain '/'" : 'Name is required';
                    return;
                }
                dialog.close();
                this._runAdd(name);
            },
        });
        dialog.open();
        nameEntry.grab_key_focus();
    }

    // refresh.mjs validates, runs `claudestatus add` (opens the browser login);
    // failures come back as its last stderr line. A modal dialog grabs all input, so it is closed
    // before the login starts (the browser must stay usable) and progress shows on the panel
    // button. The menu item stays insensitive until the add and its usage snapshot finish, so two
    // adds never overlap.
    _runAdd(name) {
        this._addItem.setSensitive(false);
        this._label.text = '…';
        const finish = refreshError => {
            this._addItem.setSensitive(true);
            if (refreshError)
                Main.notify('claudestatus', refreshError);
            this._reload(refreshError);
        };
        node(this._dir, 'refresh.mjs', ['add', name], (_out, err) => {
            if (this._destroyed)
                return;
            if (err)
                return finish(`Add account failed: ${err}`);
            // The list of accounts comes from usage.json, so snapshot it for the new one to show.
            node(this._dir, 'refresh.mjs', ['usage'], (_o, usageErr) => {
                if (!this._destroyed)
                    finish(usageErr ? `Refresh usage failed: ${usageErr}` : null);
            });
        });
    }

    destroy() {
        // Pending node() callbacks outlive the indicator; they check this before touching it.
        this._destroyed = true;
        this._dialog?.close();
        super.destroy();
    }

    _reload(refreshError = null) {
        node(this._dir, 'model.mjs', [], (out, err) => {
            if (this._destroyed)
                return;
            this._blocks.removeAll();
            if (err === NODE_NOT_FOUND) {
                this._label.text = 'no node';
                this._blocks.addMenuItem(new PopupMenu.PopupMenuItem(`✗ ${NODE_NOT_FOUND}`, {reactive: false}));
                this._blocks.addMenuItem(new PopupMenu.PopupMenuItem('Install node with nvm, then reopen this menu', {reactive: false}));
                return;
            }
            if (refreshError)
                this._blocks.addMenuItem(new PopupMenu.PopupMenuItem(`✗ ${refreshError}`, {reactive: false}));
            if (!out) {
                this._label.text = '—';
                this._blocks.addMenuItem(new PopupMenu.PopupMenuItem(`model.mjs failed: ${err}`, {reactive: false}));
                return;
            }
            const model = JSON.parse(out);
            this._label.text = model.bar;
            if (model.activeLine)  // absent when a stale deployed model.mjs predates #752
                this._blocks.addMenuItem(new PopupMenu.PopupMenuItem(model.activeLine, {reactive: false}));
            if (model.accounts.length === 0)
                this._blocks.addMenuItem(new PopupMenu.PopupMenuItem('No data yet: press Refresh usage', {reactive: false}));
            for (const a of model.accounts) {
                const item = new PopupMenu.PopupMenuItem(a.text, {reactive: false});
                item.label.style = 'font-family: monospace;';
                this._blocks.addMenuItem(item);
            }
        });
    }
});

export default class ClaudestatusBar extends Extension {
    enable() {
        this._indicator = new Indicator(HELPER_DIR, `${this.path}/icons/token-budget-symbolic.svg`);
        Main.panel.addToStatusArea(this.uuid, this._indicator);
    }

    disable() {
        this._indicator?.destroy();
        this._indicator = null;
    }
}
