package app.marten.client.bg

import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.withContext

/** Carries the admitted Binder owner across dispatch; a successor never inherits its work. */
internal suspend fun <T> synchronizeBoundCoreNetwork(
    owner: T,
    isOwnerCurrent: (T) -> Boolean,
    isCurrent: () -> Boolean,
    synchronize: (T) -> Unit,
    workerDispatcher: CoroutineDispatcher = Dispatchers.IO,
): Boolean = withContext(workerDispatcher) {
    currentCoroutineContext().ensureActive()
    if (!isCurrent() || !isOwnerCurrent(owner)) return@withContext false
    synchronize(owner)
    currentCoroutineContext().ensureActive()
    isCurrent() && isOwnerCurrent(owner)
}
