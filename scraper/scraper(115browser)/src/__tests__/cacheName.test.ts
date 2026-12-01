import { describe, expect, it } from 'vitest'
import {
  cacheBaseName,
  cacheNameMatchesVideo,
  createCacheLookup,
  durationPrefix,
  findExisting,
  spriteFileName,
  thumbFileName,
} from '../cacheName'

const grid = { cols: 5, rows: 5 }

describe('cache names', () => {
  it('prefixes the duration unless the video name already has one', () => {
    expect(durationPrefix(3723)).toBe('01.02.03_')
    expect(cacheBaseName('clip.mp4', 600)).toBe('00.10.00_clip.mp4')
    expect(cacheBaseName('00.10.00_clip.mp4', 600)).toBe('00.10.00_clip.mp4')
    expect(cacheBaseName('clip.mp4', null)).toBe('clip.mp4')
    expect(thumbFileName('clip.mp4', 600)).toBe('00.10.00_clip.mp4.jpg')
    expect(spriteFileName('clip.mp4', 600, grid)).toBe('00.10.00_clip.mp4~5x5.jpg')
  })

  it('matches the exact file name before the stripped interpretation', () => {
    expect(cacheNameMatchesVideo('00.10.00_clip.mp4.jpg', 'clip.mp4')).toBe(true)
    expect(cacheNameMatchesVideo('00.10.00_clip.mp4.jpg', '00.10.00_clip.mp4')).toBe(true)
    // a video whose own name starts with a duration prefix is not shadowed by
    // the stripped interpretation of another file
    expect(cacheNameMatchesVideo('clip.mp4.jpg', '00.10.00_clip.mp4')).toBe(false)
    expect(cacheNameMatchesVideo('00.10.00_clip.mp4~5x5.jpg', 'clip.mp4')).toBe(true)
    expect(cacheNameMatchesVideo('clip.mp4.failed-server', 'clip.mp4')).toBe(false)
  })

  it('normalizes unicode so an NFD name matches its NFC spelling', () => {
    const nfc = 'café.mp4' // café.mp4
    const nfd = 'café.mp4'
    expect(cacheNameMatchesVideo(`${nfd}.jpg`, nfc)).toBe(true)
    const lookup = createCacheLookup([`${nfd}.jpg`], grid)
    expect(lookup('café.mp4').thumb).toBe(true)
  })

  it('an exact cache file wins over the stripped key of another video', () => {
    const lookup = createCacheLookup(['00.00.01_a.mp4.jpg', 'a.mp4.jpg'], grid)
    expect(lookup('a.mp4').thumb).toBe(true)
    // the video literally named `00.00.01_a.mp4` still finds its exact file
    expect(lookup('00.00.01_a.mp4').thumb).toBe(true)
  })

  it('does not let one video shadow another when only the stripped file exists', () => {
    const lookup = createCacheLookup(['00.10.00_clip.mp4.jpg'], grid)
    expect(lookup('clip.mp4').thumb).toBe(true)
    // a different video whose name merely starts with another duration prefix
    // must not be considered cached because of this file's stripped key
    expect(lookup('00.20.00_clip.mp4').thumb).toBe(false)
  })

  it('separates thumbnails from sprite sheets and checks the grid', () => {
    const lookup = createCacheLookup(['clip.mp4.jpg', 'clip.mp4~4x4.jpg'], grid)
    expect(lookup('clip.mp4')).toEqual({ thumb: true, sprite: false })
    const matching = createCacheLookup(['clip.mp4~5x5.jpg'], grid)
    expect(matching('clip.mp4')).toEqual({ thumb: false, sprite: true })
    expect(findExisting(['clip.mp4.jpg'], 'clip.mp4', grid).thumb).toBe(true)
  })
})
