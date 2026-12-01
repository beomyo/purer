import type { FetchIO } from './FetchIO'

/**
 * 分块读取器
 */
export class ChunkReader {
  static readonly DEFAULT_LIMIT = 188 * 1024 * 2
  private offset: number = 0
  private limit: number = 0
  private io: FetchIO
  private url: string
  private count: number = 0
  private stoped: boolean = false
  private doned: boolean = false

  constructor(
    url: string,
    io: FetchIO,
    offset: number,
    limit: number = ChunkReader.DEFAULT_LIMIT,
  ) {
    this.url = url
    this.io = io
    this.offset = offset
    this.limit = limit
  }

  get isStoped() {
    return this.stoped
  }

  get isDoned() {
    return this.doned
  }

  from(offset: number) {
    this.offset = offset
    return this
  }

  take(limit: number) {
    this.limit = limit
    return this
  }

  stop() {
    this.stoped = true
  }

  async _read(start: number, end?: number) {
    return await this.io.fetchBufferRange(this.url, start, end)
  }

  async next(): Promise<ArrayBuffer | undefined> {
    if (this.doned) {
      throw new Error('chunk reader is done')
    }

    this.count++
    const start = this.offset
    // limit 为 0 表示「读到结尾」：必须省略 Range 的终点，而不是发
    // `bytes=start-start` 只取一个字节（那样 offset 永远不前进）
    const end = this.limit > 0 ? this.offset + this.limit - 1 : undefined
    const res = await this._read(start, end)

    if (res.status === 200) {
      // 服务器忽略了 Range，返回了完整响应；只消费一次，避免反复读整个文件
      this.doned = true
      return res.data
    }

    if (res.status === 206) {
      // 按实际收到的字节推进：不设上限时这是读到结尾的长度，服务器也可能
      // 因为分片短于请求而提前结束
      this.offset += res.data.byteLength
      if (this.limit > 0 ? res.contentLength < this.limit : true) {
        this.doned = true
      }
      return res.data
    }

    if (res.status === 416) {
      this.doned = true
      return undefined
    }

    throw new Error(`读取分片失败 HTTP ${res.status}`)
  }
}
