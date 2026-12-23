#!/usr/bin/env python3
"""A minimal org.freedesktop.secrets for tests: one unlocked "default" collection, plain transport, items in memory.
Usage: fake-secret-service.py [dump-file]   (the dump file, if given, is rewritten with the stored labels and attributes,
never the secrets, so a test can see what was saved without the key ever reaching a file)."""
import sys
import gi
gi.require_version("Gio", "2.0")
from gi.repository import Gio, GLib

SVC = "/org/freedesktop/secrets"
COLL = SVC + "/collection/default"
ALIAS = SVC + "/aliases/default"
SESSION = SVC + "/session/s1"
dump = sys.argv[1] if len(sys.argv) > 1 else None
items = {}   # path -> dict(attrs, label, secret)
counter = [0]

XML = """
<node>
 <interface name='org.freedesktop.Secret.Service'>
  <method name='OpenSession'><arg type='s' direction='in'/><arg type='v' direction='in'/><arg type='v' direction='out'/><arg type='o' direction='out'/></method>
  <method name='CreateCollection'><arg type='a{sv}' direction='in'/><arg type='s' direction='in'/><arg type='o' direction='out'/><arg type='o' direction='out'/></method>
  <method name='SearchItems'><arg type='a{ss}' direction='in'/><arg type='ao' direction='out'/><arg type='ao' direction='out'/></method>
  <method name='Unlock'><arg type='ao' direction='in'/><arg type='ao' direction='out'/><arg type='o' direction='out'/></method>
  <method name='Lock'><arg type='ao' direction='in'/><arg type='ao' direction='out'/><arg type='o' direction='out'/></method>
  <method name='GetSecrets'><arg type='ao' direction='in'/><arg type='o' direction='in'/><arg type='a{o(oayays)}' direction='out'/></method>
  <method name='ReadAlias'><arg type='s' direction='in'/><arg type='o' direction='out'/></method>
  <method name='SetAlias'><arg type='s' direction='in'/><arg type='o' direction='in'/></method>
  <property name='Collections' type='ao' access='read'/>
 </interface>
 <interface name='org.freedesktop.Secret.Collection'>
  <method name='Delete'><arg type='o' direction='out'/></method>
  <method name='SearchItems'><arg type='a{ss}' direction='in'/><arg type='ao' direction='out'/></method>
  <method name='CreateItem'><arg type='a{sv}' direction='in'/><arg type='(oayays)' direction='in'/><arg type='b' direction='in'/><arg type='o' direction='out'/><arg type='o' direction='out'/></method>
  <property name='Items' type='ao' access='read'/>
  <property name='Label' type='s' access='readwrite'/>
  <property name='Locked' type='b' access='read'/>
  <property name='Created' type='t' access='read'/>
  <property name='Modified' type='t' access='read'/>
 </interface>
 <interface name='org.freedesktop.Secret.Item'>
  <method name='Delete'><arg type='o' direction='out'/></method>
  <method name='GetSecret'><arg type='o' direction='in'/><arg type='(oayays)' direction='out'/></method>
  <method name='SetSecret'><arg type='(oayays)' direction='in'/></method>
  <property name='Locked' type='b' access='read'/>
  <property name='Attributes' type='a{ss}' access='readwrite'/>
  <property name='Label' type='s' access='readwrite'/>
  <property name='Created' type='t' access='read'/>
  <property name='Modified' type='t' access='read'/>
 </interface>
</node>"""
info = Gio.DBusNodeInfo.new_for_xml(XML)

def write_dump():
    if dump:
        with open(dump, "w") as f:
            for it in items.values():
                f.write("%s %s\n" % (it["label"], sorted(it["attrs"].items())))

def search(attrs):
    return [p for p, it in items.items() if all(it["attrs"].get(k) == v for k, v in attrs.items())]

def secret_of(path):
    return GLib.Variant("(oayays)", (SESSION, [], list(items[path]["secret"]), "text/plain"))

def svc_call(conn, sender, path, iface, method, params, inv):
    a = params.unpack()
    if method == "OpenSession":
        if a[0] != "plain":
            return inv.return_dbus_error("org.freedesktop.DBus.Error.NotSupported", "plain only")
        inv.return_value(GLib.Variant("(vo)", (GLib.Variant("s", ""), SESSION)))
    elif method == "CreateCollection":
        inv.return_value(GLib.Variant("(oo)", (COLL, "/")))
    elif method == "SearchItems":
        inv.return_value(GLib.Variant("(aoao)", (search(a[0]), [])))
    elif method in ("Unlock", "Lock"):
        inv.return_value(GLib.Variant("(aoo)", (a[0], "/")))
    elif method == "GetSecrets":
        inv.return_value(GLib.Variant("(a{o(oayays)})", ({p: (SESSION, [], list(items[p]["secret"]), "text/plain") for p in a[0] if p in items},)))
    elif method == "ReadAlias":
        inv.return_value(GLib.Variant("(o)", (COLL if a[0] == "default" else "/",)))
    elif method == "SetAlias":
        inv.return_value(None)

def coll_call(conn, sender, path, iface, method, params, inv):
    a = params.unpack()
    if method == "SearchItems":
        inv.return_value(GLib.Variant("(ao)", (search(a[0]),)))
    elif method == "CreateItem":
        props, secret, replace = a
        attrs = props.get("org.freedesktop.Secret.Item.Attributes", {})
        label = props.get("org.freedesktop.Secret.Item.Label", "")
        for p in search(attrs):
            if replace:
                unregister(p)
                del items[p]
        counter[0] += 1
        p = COLL + "/%d" % counter[0]
        items[p] = {"attrs": dict(attrs), "label": label, "secret": bytes(secret[2])}
        register_item(p)
        write_dump()
        inv.return_value(GLib.Variant("(oo)", (p, "/")))
    elif method == "Delete":
        inv.return_value(GLib.Variant("(o)", ("/",)))

def item_call(conn, sender, path, iface, method, params, inv):
    if method == "GetSecret":
        inv.return_value(GLib.Variant("((oayays))", (secret_of(path).unpack(),)))
    elif method == "Delete":
        unregister(path)
        del items[path]
        write_dump()
        inv.return_value(GLib.Variant("(o)", ("/",)))
    else:
        inv.return_value(None)

regs = {}
bus = None

def register_item(p):
    regs[p] = bus.register_object(p, info.lookup_interface("org.freedesktop.Secret.Item"),
                                  item_call, item_prop, None)

def unregister(p):
    bus.unregister_object(regs.pop(p))

def item_prop(conn, sender, path, iface, name):
    it = items[path]
    if name == "Attributes": return GLib.Variant("a{ss}", it["attrs"])
    if name == "Label": return GLib.Variant("s", it["label"])
    if name == "Locked": return GLib.Variant("b", False)
    return GLib.Variant("t", 0)

def coll_prop(conn, sender, path, iface, name):
    if name == "Items": return GLib.Variant("ao", list(items))
    if name == "Label": return GLib.Variant("s", "default")
    if name == "Locked": return GLib.Variant("b", False)
    return GLib.Variant("t", 0)

def svc_prop(conn, sender, path, iface, name):
    return GLib.Variant("ao", [COLL])

def main():
    global bus
    bus = Gio.bus_get_sync(Gio.BusType.SESSION)
    bus.register_object(SVC, info.lookup_interface("org.freedesktop.Secret.Service"), svc_call, svc_prop, None)
    for path in (COLL, ALIAS):
        bus.register_object(path, info.lookup_interface("org.freedesktop.Secret.Collection"), coll_call, coll_prop, None)
    Gio.bus_own_name_on_connection(bus, "org.freedesktop.secrets", Gio.BusNameOwnerFlags.NONE, None, None)
    GLib.MainLoop().run()

main()
