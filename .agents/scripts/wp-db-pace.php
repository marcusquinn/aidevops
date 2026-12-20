<?php
/**
 * Account-local admission for CLI database starts, including read-only loops.
 * SPDX-License-Identifier: MIT
 * SPDX-FileCopyrightText: 2026 Marcus Quinn
 */

/** Call immediately before EACH connect. Never remove or replace the lock directory. */
function aidevops_db_start(): void {
	$home = getenv( 'HOME' );
	if ( PHP_SAPI !== 'cli' || ! $home || '/' !== $home[0] || '/' === $home ) {
		throw new RuntimeException( 'Expected a CLI account home.' );
	}
	$path = $home . '/.aidevops-db-start';
	// Concurrent first starts can race to create it. Verify the opened inode.
	if ( ! is_dir( $path ) ) {
		@mkdir( $path, 0700 );
	}
	clearstatcache( true, $path );
	$info = lstat( $path );
	if ( ! $info || 040700 !== ( $info['mode'] & 0177777 ) || $info['uid'] !== posix_geteuid() ) {
		throw new RuntimeException( 'Unsafe account pacing directory.' );
	}
	$handle = fopen( $path, 'r' );
	if ( ! $handle ) {
		throw new RuntimeException( 'Cannot open account pacing directory.' );
	}
	try {
		$opened = fstat( $handle );
		if ( ! $opened || $opened['ino'] !== $info['ino'] || $opened['dev'] !== $info['dev'] || ! flock( $handle, LOCK_EX ) ) {
			throw new RuntimeException( 'Cannot lock account pacing directory.' );
		}
		// Wait inside the lock, including the first caller. No timestamp to race,
		// corrupt or recover after a crash. Match wp_fleet_remote.wp().
		$until = hrtime( true ) + 510000000;
		while ( ( $left = $until - hrtime( true ) ) > 0 ) {
			usleep( (int) ceil( $left / 1000 ) );
		}
	} finally {
		fclose( $handle );
	}
}
