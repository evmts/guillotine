import { execFileSync } from 'node:child_process'
import { createHash } from 'node:crypto'
import { createReadStream } from 'node:fs'
import { pathToFileURL } from 'node:url'

const registry = 'https://registry.npmjs.org'

export async function publishTarballs(tarballs, lookup = fetch, publish = (tarball) => {
	execFileSync('npm', ['publish', tarball, '--registry=' + registry, '--provenance', '--access', 'public', '--ignore-scripts'], {
		stdio: 'inherit',
	})
}) {
	if (tarballs.length === 0) throw new Error('Pass the platform tarballs followed by the SDK tarball')
	for (const tarball of tarballs) {
		const manifest = execFileSync('tar', ['-xOzf', tarball, 'package/package.json'], { encoding: 'utf8' })
		const { name, version } = JSON.parse(manifest)
		const spec = name + '@' + version
		const url = registry + '/' + encodeURIComponent(name) + '/' + encodeURIComponent(version)
		const checkPublished = async () => {
			const response = await lookup(url, { signal: AbortSignal.timeout(30_000) })
			if (response.status === 404) return false
			if (!response.ok) throw new Error('Registry lookup for ' + spec + ' returned HTTP ' + response.status)

			const existing = await response.json()
			const hash = createHash('sha512')
			for await (const chunk of createReadStream(tarball)) hash.update(chunk)
			const integrity = 'sha512-' + hash.digest('base64')
			if (existing.name !== name || existing.version !== version || existing.dist?.integrity !== integrity) {
				throw new Error('Published tarball differs for ' + spec)
			}
			return true
		}
		if (!(await checkPublished())) {
			console.log('Publishing ' + spec)
			try {
				publish(tarball)
				continue
			} catch (error) {
				if (!(await checkPublished())) {
					throw new Error(
						'Publishing ' + spec + ' failed. Once npm reflects the upload, use Re-run failed jobs on the original run to reuse the tested tarballs.',
						{ cause: error },
					)
				}
			}
		}
		console.log('Already published with matching integrity: ' + spec)
	}
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
	await publishTarballs(process.argv.slice(2))
}
