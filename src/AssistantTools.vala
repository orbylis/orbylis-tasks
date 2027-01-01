/*
 * SPDX-License-Identifier: GPL-3.0-or-later
 * SPDX-FileCopyrightText: 2027 Orbylis Desktop
 */

/**
 * The person's tasks, offered to the desktop's assistant as org.orbylis.AssistantTools1 at /org/orbylis/AssistantTools. Any program
 * outside a sandbox may call it; the assistant asks the person before it does.
 */
[DBus (name = "org.orbylis.AssistantTools1")]
public class Tasks.AssistantTools : Object {
    private const string PATH = "/org/orbylis/AssistantTools";
    private const int MAX_LISTED = 60;
    private const ECal.ClientSourceType KIND = ECal.ClientSourceType.TASKS;
    private const string EXTENSION = E.SOURCE_EXTENSION_TASK_LIST;

    // Never emitted: what the app offers does not change while it runs
    public signal void tools_changed ();

    private unowned Application app;
    private E.SourceRegistry? registry = null;
    private HashTable<string, ECal.Client> clients = new HashTable<string, ECal.Client> (str_hash, str_equal);

    [DBus (visible = false)]
    public void export (Application app, DBusConnection connection) {
        this.app = app;
        // Started for a call, the app outlives it just long enough for the reply to leave. Any longer and the
        // desktop reports a sandboxed app with no window as running in the background
        if (ApplicationFlags.IS_SERVICE in app.flags) {
            app.inactivity_timeout = 3000;
        }

        try {
            connection.register_object (PATH, this);
        } catch (IOError e) {
            warning ("The assistant cannot use this app: %s", e.message);
        }
    }

    private async E.SourceRegistry sources () throws Error {
        if (registry == null) {
            registry = yield new E.SourceRegistry (null);
        }

        return registry;
    }

    private async ECal.Client client (E.Source source) throws Error {
        if (clients[source.uid] == null) {
            var made = (ECal.Client) yield ECal.Client.connect (source, KIND, 5, null);
            var zone = ICal.Timezone.get_builtin_timezone (new TimeZone.local ().get_identifier ());
            // Times without a zone are this computer's, and repeats are worked out in it
            if (zone != null) {
                made.set_default_timezone (zone);
            }

            clients[source.uid] = made;
        }

        return clients[source.uid];
    }

    private static HashTable<string, Variant> dict () {
        return new HashTable<string, Variant> (str_hash, str_equal);
    }

    private static Variant permission (string id, string label, string description) {
        var d = new VariantDict ();
        d.insert ("id", "s", id);
        d.insert ("label", "s", label);
        d.insert ("description", "s", description);
        d.insert ("remember", "b", true);
        return d.end ();
    }

    private static Variant tool (string name, string kind, string permission, string title, string description,
                                 string schema) {
        var d = new VariantDict ();
        d.insert ("name", "s", name);
        d.insert ("kind", "s", kind);
        d.insert_value ("permissions", new Variant.strv ({ permission }));
        d.insert ("title", "s", title);
        d.insert ("description", "s", description);
        d.insert ("input-schema", "s", schema);
        d.insert ("undoable", "b", kind == "change");
        return d.end ();
    }

    private static string word (Json.Object args, string key, bool needed = false) throws IOError {
        var node = args.get_member (key);
        var text = node != null && node.get_node_type () == Json.NodeType.VALUE && node.get_value_type () == typeof (string)
            ? node.get_string () : "";
        if (needed && text == "") {
            throw new IOError.INVALID_ARGUMENT ("%s is missing".printf (key));
        }

        return text;
    }

    /* A time as a model writes it: ISO 8601, with or without a zone, or a date alone */
    private static DateTime parse (string text, out bool day_only) throws IOError {
        var value = text.strip ();
        day_only = value.length == 10;
        // GLib wants a T and the seconds, which a model often leaves out
        if (day_only) {
            value += "T00:00:00";
        } else if (value.length > 10 && value[10] == ' ') {
            value = value.substring (0, 10) + "T" + value.substring (11);
        }

        if (value.length >= 16 && (value.length == 16 || value[16] != ':')) {
            value = value.substring (0, 16) + ":00" + value.substring (16);
        }

        var time = new DateTime.from_iso8601 (value, new TimeZone.local ());
        if (time == null) {
            throw new IOError.INVALID_ARGUMENT (
                "%s is not a time such as 2027-01-05T14:00 or a date such as 2027-01-05.".printf (text)
            );
        }

        return time.to_local ();
    }

    private static int64 seconds (ICal.Time time) {
        if (time.is_date ()) {
            return new DateTime.local (time.get_year (), time.get_month (), time.get_day (), 0, 0, 0).to_unix ();
        }

        unowned ICal.Timezone? zone = time.get_timezone ();
        return (int64) time.as_timet_with_zone (zone);
    }

    private static ICal.Time stamp (DateTime time, bool day_only) {
        if (day_only) {
            var date = new DateTime.utc (time.get_year (), time.get_month (), time.get_day_of_month (), 0, 0, 0);
            return new ICal.Time.from_timet_with_zone ((time_t) date.to_unix (), 1, ICal.Timezone.get_utc_timezone ());
        }

        return new ICal.Time.from_timet_with_zone ((time_t) time.to_unix (), 0, ICal.Timezone.get_utc_timezone ());
    }

    // The one named, or the default, or the first that can be written
    private async E.Source writable (string name) throws Error {
        var reg = yield sources ();
        var candidates = new GenericArray<E.Source> ();
        var preferred = reg.default_task_list;
        if (name == "" && preferred != null) {
            candidates.add (preferred);
        }

        foreach (var source in reg.list_enabled (EXTENSION)) {
            if (name == "" || source.display_name.casefold () == name.casefold ()) {
                candidates.add (source);
            }
        }

        foreach (var source in candidates.data) {
            try {
                if (!((E.Client) yield client (source)).readonly) {
                    return source;
                }
            } catch (Error e) {
                debug ("%s: %s", source.display_name, e.message);
            }
        }

        if (name != "") {
            string[] names = {};
            foreach (var source in reg.list_enabled (EXTENSION)) {
                names += source.display_name;
            }

            throw new IOError.NOT_FOUND ("There is no task list called %s that can be added to. There are: %s.".printf (
                name, string.joinv (", ", names)
            ));
        }

        throw new IOError.NOT_FOUND ("There is nothing that can be added to.");
    }

    // The token Undo takes: which store, and what in it
    private async string create (string name, ICal.Component component) throws Error {
        var source = yield writable (name);
        var store = yield client (source);
        string uid;
        yield store.create_object (component, ECal.OperationFlags.NONE, null, out uid);
        return "%s\n%s".printf (source.uid, uid);
    }

    public async void undo (string undo_token) throws DBusError, IOError {
        var parts = undo_token.split ("\n");
        if (parts.length != 2) {
            throw new IOError.INVALID_ARGUMENT ("It cannot be found.");
        }

        app.hold ();
        try {
            var source = (yield sources ()).ref_source (parts[0]);
            if (source == null) {
                throw new IOError.NOT_FOUND ("The task list it was in is gone.");
            }

            yield (yield client (source)).remove_object (
                parts[1], null, ECal.ObjModType.ALL, ECal.OperationFlags.NONE, null
            );
        } catch (IOError e) {
            throw e;
        } catch (Error e) {
            throw new IOError.FAILED (e.message);
        } finally {
            app.release ();
        }
    }

    // Nothing here runs long enough to be stopped
    public async void cancel (string call_id) throws DBusError, IOError {
    }

    public async HashTable<string, Variant> call_tool (string name, string arguments, HashTable<string, Variant> options)
        throws DBusError, IOError {
        app.hold ();
        try {
            var root = Json.from_string (arguments == "" ? "{}" : arguments);
            if (root == null || root.get_node_type () != Json.NodeType.OBJECT) {
                throw new IOError.INVALID_ARGUMENT ("Give the arguments as an object.");
            }

            var args = root.get_object ();
            var result = dict ();
            switch (name) {
                case "list":
                    result["text"] = new Variant.string (yield list_tasks ());
                    break;
                case "add":
                    var title = word (args, "title", true);
                    result["undo-token"] = new Variant.string (yield add_task (title, word (args, "due")));
                    result["text"] = new Variant.string ("Added.");
                    result["summary"] = new Variant.string (_("Added the task \"%s\"").printf (title));
                    break;
                default:
                    throw new IOError.NOT_FOUND ("Tasks has no tool called %s.".printf (name));
            }
            return result;
        } catch (IOError e) {
            throw e;
        } catch (Error e) {
            throw new IOError.FAILED (e.message);
        } finally {
            app.release ();
        }
    }

    public async HashTable<string, Variant> describe (HashTable<string, Variant> options) throws DBusError, IOError {
        // Starts the short timeout: a service that was never held stays ten seconds, long enough to be reported
        app.hold ();
        app.release ();
        var result = dict ();
        result["version"] = new Variant.uint32 (1);
        result["permissions"] = new Variant.array (VariantType.VARDICT, {
            permission ("tasks.read", _("Read your tasks"), _("See the tasks you have not finished.")),
            permission ("tasks.write", _("Add tasks"), _("Add tasks to your lists."))
        });
        result["tools"] = new Variant.array (VariantType.VARDICT, {
            tool ("list", "read", "tasks.read", _("Look at your tasks"), "List the person's open tasks.",
                "{\"type\":\"object\",\"properties\":{}}"),
            tool ("add", "change", "tasks.write", _("Add a task"), "Add a task.",
                "{\"type\":\"object\",\"properties\":{\"title\":{\"type\":\"string\"},\"due\":{\"type\":\"string\"}},\"required\":[\"title\"]}")
        });
        return result;
    }

    private async string list_tasks () throws Error {
        var reg = yield sources ();
        var text = new StringBuilder ();
        var count = 0;
        Error? failed = null;
        var read = 0;
        foreach (var source in reg.list_enabled (EXTENSION)) {
            try {
                var list = yield client (source);
                SList<ECal.Component> found;
                yield list.get_object_list_as_comps ("(not (is-completed?))", null, out found);
                foreach (var task in found) {
                    if (++count > MAX_LISTED) {
                        continue;
                    }

                    unowned ICal.Component data = task.get_icalcomponent ();
                    var property = data.get_first_property (ICal.PropertyKind.DUE_PROPERTY);
                    var due = "";
                    if (property != null) {
                        var time = property.get_due ();
                        due = ", due " + new DateTime.from_unix_local (seconds (time)).format (
                            time.is_date () ? "%a %Y-%m-%d" : "%a %Y-%m-%d %H:%M"
                        );
                    }

                    text.append ("%s%s (%s)\n".printf (data.get_summary () ?? "", due, source.display_name));
                }

                read++;
            } catch (Error e) {
                debug ("%s: %s", source.display_name, e.message);
                failed = e;
            }
        }

        if (read == 0 && failed != null) {
            throw new IOError.FAILED ("The task lists could not be read: %s".printf (failed.message));
        }

        if (count > MAX_LISTED) {
            text.append ("And %d more.\n".printf (count - MAX_LISTED));
        }

        return text.len > 0 ? text.str : "No open tasks.";
    }

    private async string add_task (string title, string due) throws Error {
        var task = new ICal.Component.vtodo ();
        task.set_summary (title);
        if (due != "") {
            bool day;
            var time = parse (due, out day);
            task.set_due (stamp (time, day));
        }

        return yield create ("", task);
    }
}
