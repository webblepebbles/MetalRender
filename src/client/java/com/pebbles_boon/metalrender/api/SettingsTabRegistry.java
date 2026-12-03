package com.pebbles_boon.metalrender.api;

import java.util.ArrayList;
import java.util.Collections;
import java.util.List;
import java.util.function.Consumer;

public final class SettingsTabRegistry {
    public record Tab(String id, String title, Consumer<SettingsControls> builder, Runnable onOpen) {
    }

    private static final List<Tab> TABS = new ArrayList<>();

    private SettingsTabRegistry() {
    }

    public static synchronized void register(String id, String title, Consumer<SettingsControls> builder,
            Runnable onOpen) {
        TABS.removeIf(t -> t.id().equals(id));
        TABS.add(new Tab(id, title, builder, onOpen));
    }

    public static synchronized List<Tab> getTabs() {
        return Collections.unmodifiableList(new ArrayList<>(TABS));
    }

    public static synchronized int count() {
        return TABS.size();
    }

    public static synchronized Tab get(int index) {
        return index >= 0 && index < TABS.size() ? TABS.get(index) : null;
    }
}
