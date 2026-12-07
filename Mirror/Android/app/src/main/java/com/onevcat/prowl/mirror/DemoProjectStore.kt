package com.onevcat.prowl.mirror

import com.google.gson.JsonObject

/**
 * The folders and projects of a Mac that exists only in memory, for the demo (docs-ai 099). It
 * answers the project commands in the JSON shape of the Mac's `prowl` command, with the cases
 * that a client must handle: a protected folder that the Mac can or cannot read, a subfolder of a
 * repository, a project that the Mac has, and a root that changed.
 */
internal class DemoProjectStore(val home: String, private val folders: List<Folder>, projects: List<String>) {
    data class Folder(
        val path: String,
        val isRepository: Boolean = false,
        /** macOS protects the folder, as Documents or Desktop: a listing does not look inside it, and a command that names it tries it. */
        val needsMac: Boolean = false,
        /** Why the Mac cannot read the protected folder (`denied`, `no_answer`); null when macOS allows it. */
        val refusal: String? = "denied",
    )

    private val initial = projects.toList()
    private val roots = projects.toMutableList()

    /** The project roots of the Mac, in the order they were added. */
    val projects: List<String>
        get() = roots.toList()

    /** Answers a command of the `_0` body [args]; null when [kind] is not a project command. */
    fun handle(kind: String, args: JsonObject): JsonObject? = when (kind) {
        "projectsSuggest" -> suggest()
        "foldersList" -> list(args.optionalString("path") ?: home)
        "projectsResolve" -> resolveAnswer(args)
        "projectsAdd" -> add(args)
        else -> null
    }

    /** One worktree for each project added in this visit, as the Mac lists a project that has no pane. */
    fun addedWorktrees(): List<JsonObject> =
        roots.filter { it !in initial }.map { obj("id" to it, "name" to "main", "path" to it, "root_path" to it) }

    private fun suggest(): JsonObject {
        val parents = roots.map(MacPath::parent).toSet()
        val suggestions = folders.filter {
            it.isRepository && !it.needsMac && MacPath.parent(it.path) in parents && it.path !in roots
        }
        return ok(
            "projects.suggest",
            obj(
                "count" to suggestions.size,
                "suggestions" to suggestions.map {
                    obj("path" to it.path, "name" to MacPath.name(it.path), "parent_path" to MacPath.parent(it.path))
                },
            ),
        )
    }

    private fun list(requested: String): JsonObject {
        val command = "folders.list"
        val path = MacPath.trimmed(requested)
        refusal(command, path)?.let { return it }
        val entries = allPaths().filter { it != "/" && MacPath.parent(it) == path }
            .sortedWith(compareBy(String.CASE_INSENSITIVE_ORDER, MacPath::name))
            .map { child ->
                val folder = folders.firstOrNull { it.path == child }
                val needsMac = folder?.needsMac == true && roots.none { MacPath.isInside(child, it) }
                val name = MacPath.name(child)
                obj(
                    "name" to name, "path" to child, "is_repository" to (folder?.isRepository == true),
                    "is_accessible" to !needsMac, "is_hidden" to name.startsWith("."),
                    "already_added" to (child in roots), "needs_mac" to needsMac,
                )
            }
        return ok(
            command,
            obj(
                "path" to path, "home" to home, "entries" to entries, "omitted_count" to 0,
                "parent_path" to MacPath.parent(path).takeIf { path != "/" },
            ),
        )
    }

    private fun resolveAnswer(args: JsonObject): JsonObject {
        val command = "projects.resolve"
        val path = args.optionalString("path") ?: return missing(command)
        return when (val resolution = resolve(path, command)) {
            is Resolution.Root -> ok(command, project(path, resolution))
            is Resolution.Refused -> resolution.response
        }
    }

    private fun add(args: JsonObject): JsonObject {
        val command = "projects.add"
        val path = args.optionalString("path") ?: return missing(command)
        val expected = args.optionalString("expected_root") ?: return missing(command)
        val root = when (val resolution = resolve(path, command)) {
            is Resolution.Root -> resolution
            is Resolution.Refused -> return resolution.response
        }
        if (root.path != expected) return failure(
            command, "PROJECT_TARGET_CHANGED", "The folder makes another project now.",
            obj("expected_root" to expected, "root" to root.path),
        )
        val data = project(path, root)
        if (root.path !in roots) roots += root.path
        data.addProperty("worktree_id", root.path)
        return ok(command, data)
    }

    private sealed interface Resolution {
        data class Root(val path: String, val isRepository: Boolean) : Resolution

        data class Refused(val response: JsonObject) : Resolution
    }

    /** The project that [requested] makes: its repository, else the folder itself. */
    private fun resolve(requested: String, command: String): Resolution {
        val path = MacPath.trimmed(requested)
        refusal(command, path)?.let { return Resolution.Refused(it) }
        val repository = folders.filter { it.isRepository && MacPath.isInside(path, it.path) }.maxByOrNull { it.path.length }
        return Resolution.Root(repository?.path ?: path, repository != null)
    }

    private fun missing(command: String) = failure(command, "INVALID_ARGUMENT", "The path is missing.")

    /** The refusal for a path that is not absolute, not a folder, or in a protected folder that the Mac cannot read. */
    private fun refusal(command: String, path: String): JsonObject? {
        if (!path.startsWith("/")) return failure(command, "INVALID_ARGUMENT", "The path is not absolute.")
        val protected = folders.firstOrNull { it.needsMac && MacPath.isInside(path, it.path) }
        val reason = protected?.refusal
        if (reason != null && roots.none { MacPath.isInside(path, it) }) return failure(
            command, "FOLDER_NEEDS_MAC", "macOS does not let Prowl read this folder.",
            obj("path" to protected.path, "reason" to reason),
        )
        if (path !in allPaths()) return failure(command, "PATH_NOT_FOUND", "No folder is at this path.")
        return null
    }

    private fun project(requested: String, root: Resolution.Root) = obj(
        "requested_path" to requested, "root" to root.path, "name" to MacPath.name(root.path),
        "kind" to (if (root.isRepository) "git" else "plain"), "already_added" to (root.path in roots),
    )

    /** The folders, the folders above them, and the home folder. */
    private fun allPaths(): Set<String> {
        val paths = mutableSetOf("/")
        for (path in folders.map { it.path } + roots + home) {
            var current = path
            while (current != "/" && paths.add(current)) current = MacPath.parent(current)
        }
        return paths
    }

    companion object {
        const val HOME = "/Users/demo"

        /**
         * The demo Mac: the projects of the demo content in `~/Projects`, more repositories there,
         * and the protected folders of a home folder.
         */
        fun standard(projects: List<String> = DemoContent.standard().map { it.worktree.rootPath }.distinct()): DemoProjectStore {
            val folder = "$HOME/Projects"
            return DemoProjectStore(
                HOME,
                listOf(
                    // As on most Macs, Prowl is allowed the protected folders.
                    Folder("$HOME/Desktop", needsMac = true, refusal = null),
                    Folder("$HOME/Documents", needsMac = true, refusal = null),
                    Folder("$HOME/Downloads", needsMac = true, refusal = null),
                    Folder("$HOME/Library", needsMac = true, refusal = null),
                    Folder("$HOME/.config"),
                    // Suggestions come newest first: the order of this list.
                    Folder("$folder/Rainbow", isRepository = true),
                    Folder("$folder/Rainbow/Sources"),
                    Folder("$folder/Rainbow/Tests"),
                    Folder("$folder/APNGKit", isRepository = true),
                    Folder("$folder/Scratch"),
                    Folder("$HOME/Sites/onevcat.com", isRepository = true),
                ) + projects.map { Folder(it, isRepository = true) },
                projects,
            )
        }

        private fun ok(command: String, data: JsonObject) = obj("ok" to true, "command" to command, "data" to data)

        private fun failure(command: String, code: String, message: String, details: JsonObject? = null) = obj(
            "ok" to false, "command" to command,
            "error" to obj("code" to code, "message" to message, "details" to details),
        )
    }
}
