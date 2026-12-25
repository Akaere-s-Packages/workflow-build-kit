#!/usr/bin/env bash
# Usage: publish.sh
# Publishes all .deb artifacts in $DIST into a GPG-signed APT repository,
# retains only the newest release per package branch, updates $VERSIONS_FILE,
# and syncs to either a local directory ($REPO_DEST) or Cloudflare R2 / S3
# ($R2_BUCKET + $R2_ENDPOINT + $R2_ACCESS_KEY_ID + $R2_SECRET_ACCESS_KEY via
# `aws s3` or `mc`).
#
# Optional:
#   ATTEST_DIR      Directory where newly published .deb files are copied for
#                   `actions/attest-build-provenance`.

source "$(dirname "$0")/lib.sh"

DEB_ARCHS=(amd64 arm64)
REPO_ORIGIN=${REPO_ORIGIN:-Akaere}
REPO_LABEL=${REPO_LABEL:-"Akaere Packages"}
KEY_FILENAME=${KEY_FILENAME:-akaere.gpg}

mode=
s3_tool=
if [[ -n ${REPO_DEST:-} ]]; then
  mode=local
elif [[ -n ${R2_BUCKET:-} ]]; then
  mode=r2
  : "${R2_ENDPOINT:?}" "${R2_ACCESS_KEY_ID:?}" "${R2_SECRET_ACCESS_KEY:?}"
  if command -v aws >/dev/null 2>&1; then
    s3_tool=aws
  elif command -v mc >/dev/null 2>&1; then
    s3_tool=mc
  else
    die "either aws CLI or mc (MinIO client) is required for R2 publishing"
  fi
else
  die "either REPO_DEST (local directory) or R2_BUCKET (Cloudflare R2) must be set"
fi

for tool in dpkg-deb apt-ftparchive gpg jq xz gzip; do
  command -v "$tool" >/dev/null 2>&1 || die "$tool is required for publish.sh"
done

if [[ -z ${GPG_KEY_ID:-} ]]; then
  GPG_KEY_ID=$(gpg --list-secret-keys --with-colons 2>/dev/null | awk -F: '/^fpr:/ { print $10; exit }')
  [[ -n $GPG_KEY_ID ]] || die "GPG_KEY_ID not set and no secret key found in GPG keyring"
fi

drop_release() {
  load_package "$1"
  rm -f "${DIST:?}/manifest/${1:?}@${2:?}@"* "${DIST:?}/${1:?}_${2:?}-${RELEASE:?}_"*.deb
}

shopt -s nullglob
for m in "$DIST"/manifest/*@*@*; do
  m=$(basename "$m")
  name=${m%%@*}
  rest=${m#*@}
  version=${rest%@*}
  load_package "$name"
  for a in "${ARCHS[@]}"; do
    [[ -e $DIST/manifest/$name@$version@$a ]] && continue
    warn "skip $name $version: missing architecture $a"
    drop_release "$name" "$version"
    break
  done
done
shopt -u nullglob

[[ -n $(find "$DIST" -maxdepth 1 -name '*.deb' -print -quit 2>/dev/null) || ${ALLOW_EMPTY_PUBLISH:-false} == true ]] ||
  die "nothing to publish in $DIST"

repo=$WORK/repo
rm -rf "${repo:?}" "${WORK:?}/remote-files" "${WORK:?}/indexed-debs"
mkdir -p "$repo"
touch "$WORK/remote-files" "$WORK/indexed-debs"

gpg_args=(--batch --yes --local-user "$GPG_KEY_ID")
if [[ -n ${GPG_PASSPHRASE:-} ]]; then
  install -m600 /dev/null "$WORK/passphrase"
  printf '%s' "$GPG_PASSPHRASE" > "$WORK/passphrase"
  gpg_args+=(--pinentry-mode loopback --passphrase-file "$WORK/passphrase")
fi

aws_r2() {
  AWS_ACCESS_KEY_ID="$R2_ACCESS_KEY_ID" \
  AWS_SECRET_ACCESS_KEY="$R2_SECRET_ACCESS_KEY" \
  AWS_DEFAULT_REGION="auto" \
  aws s3 --endpoint-url "$R2_ENDPOINT" "$@"
}

mc_alias=akaere-r2
if [[ $mode == local ]]; then
  mkdir -p "$REPO_DEST"
  if [[ -d $REPO_DEST/deb/dists ]]; then
    mkdir -p "$repo/deb"
    cp -a "$REPO_DEST/deb/dists" "$repo/deb/dists"
  fi
  if [[ -d $REPO_DEST/deb/pool ]]; then
    (cd "$REPO_DEST" && find deb/pool -type f -name '*.deb') > "$WORK/remote-files"
    mkdir -p "$repo/deb"
    cp -al "$REPO_DEST/deb/pool" "$repo/deb/pool" 2>/dev/null || cp -a "$REPO_DEST/deb/pool" "$repo/deb/pool"
  fi
elif [[ $s3_tool == aws ]]; then
  log "pull existing APT metadata from R2 ($R2_BUCKET/deb/dists) via aws s3"
  mkdir -p "$repo/deb/dists"
  aws_r2 sync "s3://$R2_BUCKET/deb/dists" "$repo/deb/dists" --only-show-errors >/dev/null 2>&1 || true
  aws_r2 ls --recursive "s3://$R2_BUCKET/deb/pool/" 2>/dev/null |
    awk '$NF ~ /\.deb$/ { print $NF }' > "$WORK/remote-files" || true
else
  log "pull existing APT metadata from R2 ($R2_BUCKET/deb/dists) via mc"
  mc alias set "$mc_alias" "$R2_ENDPOINT" "$R2_ACCESS_KEY_ID" "$R2_SECRET_ACCESS_KEY" >/dev/null
  mc cp --recursive "$mc_alias/$R2_BUCKET/deb/dists" "$repo/deb/" >/dev/null 2>&1 || true
  mc find "$mc_alias/$R2_BUCKET/deb/pool" --name '*.deb' 2>/dev/null |
    sed "s|^$mc_alias/$R2_BUCKET/||" > "$WORK/remote-files" || true
fi

if [[ -d $repo/deb/dists ]]; then
  find "$repo/deb/dists" -path '*/binary-*/Packages' -exec sed -n 's/^Filename: //p' {} + 2>/dev/null |
    sort -u > "$WORK/indexed-debs" || true
fi

shopt -s nullglob
for f in "$DIST"/*.deb; do
  if grep -qF "/$(basename "$f")" "$WORK/indexed-debs"; then
    warn "$(basename "$f") is already published, keeping existing copy (bump RELEASE to rebuild)"
    rm -f "$f"
  fi
done

avail() {
  local f
  if [[ -f $repo/deb/dists/stable/main/binary-$1/Packages ]]; then
    awk -v RS= '{
      delete f
      for (i = 1; i <= split($0, l, "\n"); i++) {
        idx = index(l[i], ": ")
        if (idx > 0) f[substr(l[i], 1, idx - 1)] = substr(l[i], idx + 2)
      }
      if (f["Package"] != "") print f["Package"], f["Version"]
    }' "$repo/deb/dists/stable/main/binary-$1/Packages"
  fi
  for f in "$DIST"/*_"$1".deb "$DIST"/*_all.deb; do
    [[ -e $f ]] || continue
    echo "$(dpkg-deb -f "$f" Package) $(dpkg-deb -f "$f" Version)"
  done
}

satisfied() {
  local list clause alt dep op ver ok n v
  list=$(avail "$2")
  while read -r clause; do
    clause=${clause#"${clause%%[![:space:]]*}"}
    clause=${clause%"${clause##*[![:space:]]}"}
    [[ -n $clause ]] || continue
    ok=false
    while read -r alt; do
      read -r dep op ver <<< "${alt//[()]/ }"
      dep=${dep%%:*}
      [[ -n $dep ]] || continue
      [[ -f $DEB_ROOT/packages/$dep/package.sh ]] || { ok=true; break; }
      while read -r n v; do
        [[ $n == "$dep" ]] || continue
        if [[ -z ${op:-} ]] || dpkg --compare-versions "$v" "$op" "$ver"; then
          ok=true
          break 2
        fi
      done <<< "$list"
    done < <(tr '|' '\n' <<< "$clause")
    $ok || return 1
  done < <(tr ',' '\n' <<< "$1")
}

while :; do
  changed=false
  for f in "$DIST"/*.deb; do
    [[ -e $f ]] || continue
    arch=$(dpkg-deb -f "$f" Architecture)
    [[ $arch != all ]] || arch=${DEB_ARCHS[0]}
    satisfied "$(dpkg-deb -f "$f" Depends)" "$arch" && continue
    name=$(dpkg-deb -f "$f" Package)
    version=$(dpkg-deb -f "$f" Version)
    version=${version#*:}
    warn "skip $name ${version%-*}: intra-repo dependency not yet available"
    drop_release "$name" "${version%-*}"
    changed=true
  done
  $changed || break
done

debs=("$DIST"/*.deb)
shopt -u nullglob
[[ ${#debs[@]} -gt 0 ]] || log "no new .deb files, refreshing repository indexes"

RETIRED=
if [[ -f $VERSIONS_FILE ]]; then
  RETIRED=$(jq -r 'keys[]' "$VERSIONS_FILE" | while read -r name; do
    [[ -f $DEB_ROOT/packages/$name/package.sh ]] || echo "$name"
  done | xargs)
fi
[[ -z $RETIRED ]] || log "retire $RETIRED"

if [[ -n ${ATTEST_DIR:-} ]]; then
  mkdir -p "$ATTEST_DIR"
fi

new_pool_files=()
for f in "${debs[@]}"; do
  name=$(dpkg-deb -f "$f" Package)
  case $name in
    lib?*) prefix=${name:0:4} ;;
    *) prefix=${name:0:1} ;;
  esac
  rel_pool="pool/main/$prefix/$name/$(basename "$f")"
  install -Dm644 "$f" "$repo/deb/$rel_pool"
  new_pool_files+=("$rel_pool")
  if [[ -n ${ATTEST_DIR:-} ]]; then
    cp "$f" "$ATTEST_DIR/"
  fi
done

dists=$repo/deb/dists/stable
drop_debs=()
for arch in "${DEB_ARCHS[@]}"; do
  dir=$dists/main/binary-$arch
  mkdir -p "$dir"
  touch "$dir/Packages"
  if [[ $mode == local ]]; then
    : > "$dir/Packages"
  else
    if [[ -s $dir/Packages ]]; then
      printf '\n' >> "$dir/Packages"
    fi
  fi
  if [[ -d $repo/deb/pool ]]; then
    (cd "$repo/deb" && apt-ftparchive --arch "$arch" packages pool) >> "$dir/Packages"
  fi
  mapfile -t drop < <(
    awk -v RS= '{
      delete f
      for (i = 1; i <= split($0, l, "\n"); i++) {
        idx = index(l[i], ": ")
        if (idx > 0) f[substr(l[i], 1, idx - 1)] = substr(l[i], idx + 2)
      }
      if (f["Package"] != "") print f["Package"], f["Version"], f["Filename"]
    }' "$dir/Packages" | stale
  )
  if [[ ${#drop[@]} -gt 0 ]]; then
    printf '%s\n' "${drop[@]}" > "$WORK/drop"
    drop_debs+=("${drop[@]}")
    awk -v ORS='\n\n' '
      FILENAME == ARGV[1] { if ($0 != "") drop["Filename: " $0] = 1; next }
      {
        for (i = 1; i <= split($0, l, "\n"); i++) {
          if (l[i] in drop) next
        }
        print
      }
    ' RS='\n' "$WORK/drop" RS= "$dir/Packages" > "$dir/Packages.tmp"
    mv "$dir/Packages.tmp" "$dir/Packages"
  fi
  gzip -9nkf "$dir/Packages"
  xz -kf "$dir/Packages"
done

touch "$dists/Release"
mv "$dists/Release" "$WORK/Release.old"
rm -f "$dists/Release.gpg" "$dists/InRelease"
apt-ftparchive \
  -o APT::FTPArchive::DoByHash=true \
  -o APT::FTPArchive::Release::Origin="$REPO_ORIGIN" \
  -o APT::FTPArchive::Release::Label="$REPO_LABEL" \
  -o APT::FTPArchive::Release::Suite=stable \
  -o APT::FTPArchive::Release::Codename=stable \
  -o APT::FTPArchive::Release::Architectures="${DEB_ARCHS[*]}" \
  -o APT::FTPArchive::Release::Components=main \
  -o APT::FTPArchive::Release::Description="$REPO_LABEL APT Repository" \
  release "$dists" > "$WORK/Release"
mv "$WORK/Release" "$dists/Release"

awk '/^ / { print $1 }' "$WORK/Release.old" "$dists/Release" | sort -u > "$WORK/hashes"
find "$dists" -path '*/by-hash/*' -type f | while read -r f; do
  grep -qxF "$(basename "$f")" "$WORK/hashes" || rm -f "$f"
done

gpg "${gpg_args[@]}" --armor --detach-sign --output "$dists/Release.gpg" "$dists/Release"
gpg "${gpg_args[@]}" --clearsign --output "$dists/InRelease" "$dists/Release"

gpg --armor --export "$GPG_KEY_ID" > "$repo/$KEY_FILENAME"
cp "$repo/$KEY_FILENAME" "$repo/deb/$KEY_FILENAME"

awk -v RS= '{
  delete f
  for (i = 1; i <= split($0, l, "\n"); i++) {
    idx = index(l[i], ": ")
    if (idx > 0) f[substr(l[i], 1, idx - 1)] = substr(l[i], idx + 2)
  }
  if (f["Package"] != "") {
    v = f["Version"]
    sub(/^[0-9]+:/, "", v)
    print f["Package"], v
  }
}' "$dists"/main/binary-*/Packages | sort -u | while read -r name version; do
  if [[ -f $DEB_ROOT/packages/$name/package.sh ]]; then
    echo "$name $version"
  fi
done | jq -Rn '
  [inputs | split(" ") | {key: .[0], value: .[1]}]
  | group_by(.key)
  | map({
      key: .[0].key,
      value: (map(.value) | sort_by([splits("[.-]")] | map(tonumber? // .)) | reverse)
    })
  | from_entries
' > "$VERSIONS_FILE"

sed -n 's/^Filename: //p' "$dists"/main/binary-*/Packages | sort -u > "$WORK/final-debs"
while read -r f; do
  [[ -n $f ]] || continue
  rel=${f#deb/}
  grep -qxF "$rel" "$WORK/final-debs" || drop_debs+=("$rel")
done < "$WORK/remote-files"

if [[ $mode == local ]]; then
  log "sync APT repository to $REPO_DEST"
  if [[ ${#drop_debs[@]} -gt 0 ]]; then
    while read -r rel; do
      [[ -n $rel ]] && rm -f "$repo/deb/$rel"
    done < <(printf '%s\n' "${drop_debs[@]}" | sort -u)
    find "$repo/deb/pool" -type d -empty -delete 2>/dev/null || true
  fi
  if [[ ! -f $REPO_DEST/$KEY_FILENAME ]]; then
    install -Dm644 "$repo/$KEY_FILENAME" "$REPO_DEST/$KEY_FILENAME"
  fi
  install -Dm644 "$repo/deb/$KEY_FILENAME" "$REPO_DEST/deb/$KEY_FILENAME"
  install -Dm644 "$DEB_KIT_DIR/repo.sh" "$REPO_DEST/deb/repo.sh"
  if [[ -d $repo/deb/pool ]]; then
    rm -rf "$REPO_DEST/deb/pool.tmp"
    cp -a "$repo/deb/pool" "$REPO_DEST/deb/pool.tmp"
    rm -rf "$REPO_DEST/deb/pool"
    mv "$REPO_DEST/deb/pool.tmp" "$REPO_DEST/deb/pool"
  fi
  rm -rf "$REPO_DEST/deb/dists.tmp"
  cp -a "$repo/deb/dists" "$REPO_DEST/deb/dists.tmp"
  rm -rf "$REPO_DEST/deb/dists"
  mv "$REPO_DEST/deb/dists.tmp" "$REPO_DEST/deb/dists"
elif [[ $s3_tool == aws ]]; then
  log "upload pool packages to R2 ($R2_BUCKET/deb/pool) via aws s3"
  for rel_pool in "${new_pool_files[@]}"; do
    aws_r2 cp "$repo/deb/$rel_pool" "s3://$R2_BUCKET/deb/$rel_pool" --only-show-errors
  done
  log "upload public key and APT indexes to R2 ($R2_BUCKET/deb/dists)"
  aws_r2 cp "$repo/$KEY_FILENAME" "s3://$R2_BUCKET/$KEY_FILENAME" --only-show-errors || warn "could not update bucket-root $KEY_FILENAME"
  aws_r2 cp "$repo/deb/$KEY_FILENAME" "s3://$R2_BUCKET/deb/$KEY_FILENAME" --only-show-errors
  aws_r2 cp "$DEB_KIT_DIR/repo.sh" "s3://$R2_BUCKET/deb/repo.sh" --only-show-errors
  aws_r2 sync --delete "$repo/deb/dists" "s3://$R2_BUCKET/deb/dists" --only-show-errors
  if [[ ${#drop_debs[@]} -gt 0 ]]; then
    while read -r rel; do
      [[ -n $rel ]] || continue
      log "delete superseded R2 object deb/$rel"
      aws_r2 rm "s3://$R2_BUCKET/deb/$rel" --only-show-errors || true
    done < <(printf '%s\n' "${drop_debs[@]}" | sort -u)
  fi
else
  log "upload pool packages to R2 ($R2_BUCKET/deb/pool) via mc"
  for rel_pool in "${new_pool_files[@]}"; do
    mc cp "$repo/deb/$rel_pool" "$mc_alias/$R2_BUCKET/deb/$rel_pool" >/dev/null
  done
  log "upload public key and APT indexes to R2 ($R2_BUCKET/deb/dists)"
  mc cp "$repo/$KEY_FILENAME" "$mc_alias/$R2_BUCKET/$KEY_FILENAME" >/dev/null || warn "could not update bucket-root $KEY_FILENAME"
  mc cp "$repo/deb/$KEY_FILENAME" "$mc_alias/$R2_BUCKET/deb/$KEY_FILENAME" >/dev/null
  mc cp "$DEB_KIT_DIR/repo.sh" "$mc_alias/$R2_BUCKET/deb/repo.sh" >/dev/null
  mc mirror --overwrite --remove "$repo/deb/dists" "$mc_alias/$R2_BUCKET/deb/dists" >/dev/null
  if [[ ${#drop_debs[@]} -gt 0 ]]; then
    while read -r rel; do
      [[ -n $rel ]] || continue
      log "delete superseded R2 object deb/$rel"
      mc rm "$mc_alias/$R2_BUCKET/deb/$rel" >/dev/null || true
    done < <(printf '%s\n' "${drop_debs[@]}" | sort -u)
  fi
fi

log "published successfully"
